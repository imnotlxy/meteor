//! Shortcodes of MSC4027 custom image reactions.
//!
//! The SDK timeline groups reactions by key but keeps no other reaction
//! content, so `com.beeper.reaction.shortcode` is looked up in the event cache
//! ahead of each projection and remembered by reaction event id, which lets the
//! synchronous projection attach it to the grouped reaction.

use futures_util::future::join_all;
use matrix_sdk::{
    Room,
    ruma::{EventId, OwnedEventId},
};
use matrix_sdk_ui::timeline::{ReactionInfo, ReactionStatus, TimelineItem};
use once_cell::sync::Lazy;
use std::{collections::HashMap, sync::RwLock};

pub(super) const SHORTCODE_FIELD: &str = "com.beeper.reaction.shortcode";

/// `None` records a reaction event without a usable shortcode, so it isn't
/// looked up again.
static SHORTCODES_BY_REACTION_EVENT_ID: Lazy<RwLock<HashMap<OwnedEventId, Option<String>>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

/// Shortcodes this device sent, by reaction key. The local echo of a reaction
/// has no event id yet, and the SDK hides its transaction id.
static SENT_SHORTCODES_BY_KEY: Lazy<RwLock<HashMap<String, String>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

pub(super) fn is_image_reaction_key(key: &str) -> bool {
    key.starts_with("mxc://")
}

/// The shortcode as sent on the wire, wrapped in colons like other clients do.
pub(super) fn wire_shortcode(shortcode: &str) -> Option<String> {
    let name = shortcode.trim().trim_matches(':').trim();
    (!name.is_empty()).then(|| format!(":{name}:"))
}

pub(super) fn shortcode_from_reaction_json(event: &serde_json::Value) -> Option<String> {
    event
        .get("content")?
        .get(SHORTCODE_FIELD)?
        .as_str()
        .map(str::trim)
        .filter(|shortcode| !shortcode.is_empty())
        .map(str::to_owned)
}

pub(super) fn remember_sent_shortcode(key: &str, shortcode: &str) {
    if let Ok(mut shortcodes) = SENT_SHORTCODES_BY_KEY.write() {
        shortcodes.insert(key.to_owned(), shortcode.to_owned());
    }
}

/// The shortcode of the first sender whose reaction carries one.
pub(super) fn reaction_group_shortcode<'a>(
    key: &str,
    reactions: impl IntoIterator<Item = &'a ReactionInfo>,
) -> Option<String> {
    if !is_image_reaction_key(key) {
        return None;
    }
    let by_event_id = SHORTCODES_BY_REACTION_EVENT_ID.read().ok()?;
    reactions
        .into_iter()
        .find_map(|reaction| match &reaction.status {
            ReactionStatus::RemoteToRemote(event_id) => by_event_id.get(event_id).cloned()?,
            ReactionStatus::LocalToRemote(_) | ReactionStatus::LocalToLocal(_) => {
                SENT_SHORTCODES_BY_KEY.read().ok()?.get(key).cloned()
            }
        })
}

fn unresolved_reaction_event_ids<'a>(
    items: impl IntoIterator<Item = &'a TimelineItem>,
) -> Vec<OwnedEventId> {
    let Ok(by_event_id) = SHORTCODES_BY_REACTION_EVENT_ID.read() else {
        return Vec::new();
    };
    let mut event_ids = Vec::new();
    for item in items {
        let Some(reactions) = item
            .as_event()
            .and_then(|event| event.content().reactions())
        else {
            continue;
        };
        for (_, by_sender) in reactions
            .iter()
            .filter(|(key, _)| is_image_reaction_key(key))
        {
            for reaction in by_sender.values() {
                if let ReactionStatus::RemoteToRemote(event_id) = &reaction.status
                    && !by_event_id.contains_key(event_id)
                    && !event_ids.contains(event_id)
                {
                    event_ids.push(event_id.clone());
                }
            }
        }
    }
    event_ids
}

/// Loads the shortcodes of image reactions in `items` that haven't been seen
/// yet, so the projection that follows can show them.
pub(super) async fn resolve_reaction_shortcodes<'a>(
    room: &Room,
    items: impl IntoIterator<Item = &'a TimelineItem>,
) {
    let event_ids = unresolved_reaction_event_ids(items);
    if event_ids.is_empty() {
        return;
    }
    let resolved = join_all(
        event_ids
            .iter()
            .map(|event_id| load_reaction_shortcode(room, event_id)),
    )
    .await;
    // A failed lookup is remembered as "no shortcode" too: retrying it on
    // every timeline update would delay them all, and only the label suffers.
    if let Ok(mut by_event_id) = SHORTCODES_BY_REACTION_EVENT_ID.write() {
        by_event_id.extend(event_ids.into_iter().zip(resolved));
    }
}

async fn load_reaction_shortcode(room: &Room, event_id: &EventId) -> Option<String> {
    let event = room.load_or_fetch_event(event_id, None).await.ok()?;
    let json = event.raw().deserialize_as::<serde_json::Value>().ok()?;
    shortcode_from_reaction_json(&json)
}

pub(super) fn clear_reaction_shortcodes() {
    if let Ok(mut by_event_id) = SHORTCODES_BY_REACTION_EVENT_ID.write() {
        by_event_id.clear();
    }
    if let Ok(mut sent) = SENT_SHORTCODES_BY_KEY.write() {
        sent.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::{MilliSecondsSinceUnixEpoch, owned_event_id};
    use serde_json::json;

    fn remote_reaction(event_id: &OwnedEventId) -> ReactionInfo {
        ReactionInfo {
            timestamp: MilliSecondsSinceUnixEpoch::now(),
            status: ReactionStatus::RemoteToRemote(event_id.clone()),
        }
    }

    fn remember(event_id: &OwnedEventId, shortcode: Option<&str>) {
        if let Ok(mut by_event_id) = SHORTCODES_BY_REACTION_EVENT_ID.write() {
            by_event_id.insert(event_id.clone(), shortcode.map(str::to_owned));
        }
    }

    #[test]
    fn extracts_shortcode_next_to_relation() {
        let event = json!({
            "type": "m.reaction",
            "content": {
                "m.relates_to": {
                    "rel_type": "m.annotation",
                    "event_id": "$target",
                    "key": "mxc://localhost/party",
                },
                SHORTCODE_FIELD: " :party: ",
            },
        });
        assert_eq!(
            shortcode_from_reaction_json(&event).as_deref(),
            Some(":party:")
        );
    }

    #[test]
    fn ignores_missing_or_blank_shortcode() {
        let missing = json!({ "content": { "m.relates_to": { "key": "mxc://a/b" } } });
        let blank = json!({ "content": { SHORTCODE_FIELD: "  " } });
        let wrong_type = json!({ "content": { SHORTCODE_FIELD: 3 } });
        assert_eq!(shortcode_from_reaction_json(&missing), None);
        assert_eq!(shortcode_from_reaction_json(&blank), None);
        assert_eq!(shortcode_from_reaction_json(&wrong_type), None);
    }

    #[test]
    fn wraps_shortcode_in_colons_once() {
        assert_eq!(wire_shortcode("party").as_deref(), Some(":party:"));
        assert_eq!(wire_shortcode(":party:").as_deref(), Some(":party:"));
        assert_eq!(wire_shortcode(" :: "), None);
    }

    #[test]
    fn group_uses_first_sender_with_a_shortcode() {
        let without = owned_event_id!("$group-without");
        let first = owned_event_id!("$group-first");
        let second = owned_event_id!("$group-second");
        remember(&without, None);
        remember(&first, Some(":party:"));
        remember(&second, Some(":fiesta:"));
        let reactions = [
            remote_reaction(&without),
            remote_reaction(&first),
            remote_reaction(&second),
        ];

        assert_eq!(
            reaction_group_shortcode("mxc://localhost/party", &reactions).as_deref(),
            Some(":party:")
        );
    }

    #[test]
    fn group_without_shortcodes_or_emoji_key_has_none() {
        let unresolved = owned_event_id!("$group-unresolved");
        let plain = owned_event_id!("$group-plain");
        remember(&plain, None);
        let reactions = [remote_reaction(&unresolved), remote_reaction(&plain)];
        assert_eq!(
            reaction_group_shortcode("mxc://localhost/x", &reactions),
            None
        );

        let tagged = owned_event_id!("$group-emoji");
        remember(&tagged, Some(":thumbsup:"));
        assert_eq!(
            reaction_group_shortcode("👍", &[remote_reaction(&tagged)]),
            None
        );
    }
}
