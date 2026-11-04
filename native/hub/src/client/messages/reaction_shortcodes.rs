//! Shortcodes of MSC4027 custom image reactions.
//!
//! The SDK timeline groups reactions by key but keeps no other reaction
//! content, so `com.beeper.reaction.shortcode` is looked up in the event cache
//! (or on the homeserver) in the background and remembered by reaction event
//! id, which lets the synchronous projection attach it to the grouped
//! reaction once it is known.

use crate::client::session::registry::{Session, SessionLocal};
use futures_util::future::join_all;
use matrix_sdk::{
    Room,
    ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId},
};
use matrix_sdk_ui::timeline::{ReactionInfo, ReactionStatus, TimelineItem};
use std::{
    collections::{HashMap, HashSet},
    sync::{Mutex, RwLock},
};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;

pub(in crate::client) const SHORTCODE_FIELD: &str = "com.beeper.reaction.shortcode";

/// `None` records a reaction event without a usable shortcode, so it isn't
/// looked up again.
static SHORTCODES_BY_REACTION_EVENT_ID: SessionLocal<
    RwLock<HashMap<OwnedEventId, Option<String>>>,
> = SessionLocal::new(|| RwLock::new(HashMap::new()));

/// Reaction events whose lookup is under way, so it isn't started twice.
static PENDING_REACTION_EVENT_IDS: SessionLocal<Mutex<HashSet<OwnedEventId>>> =
    SessionLocal::new(|| Mutex::new(HashSet::new()));

/// Bumped whenever shortcodes looked up in a room are remembered, for the
/// timelines of that room to project them again. Kept for good: a timeline
/// following a room stops once its sender is gone.
static RESOLVED_SHORTCODES_BY_ROOM: SessionLocal<Mutex<HashMap<OwnedRoomId, watch::Sender<u64>>>> =
    SessionLocal::new(|| Mutex::new(HashMap::new()));

/// Bumped by [`clear_reaction_shortcodes`], so a lookup the ended session
/// started remembers nothing.
static SHORTCODES_GENERATION: SessionLocal<RwLock<u64>> = SessionLocal::new(|| RwLock::new(0));

/// Shortcodes this device sent, by reaction key. The local echo of a reaction
/// has no event id yet, and the SDK hides its transaction id.
static SENT_SHORTCODES_BY_KEY: SessionLocal<RwLock<HashMap<String, String>>> =
    SessionLocal::new(|| RwLock::new(HashMap::new()));

pub(in crate::client) fn is_image_reaction_key(key: &str) -> bool {
    key.starts_with("mxc://")
}

/// The shortcode as sent on the wire, wrapped in colons like other clients do.
pub(in crate::client) fn wire_shortcode(shortcode: &str) -> Option<String> {
    let name = shortcode.trim().trim_matches(':').trim();
    (!name.is_empty()).then(|| format!(":{name}:"))
}

pub(in crate::client) fn shortcode_from_reaction_json(event: &serde_json::Value) -> Option<String> {
    event
        .get("content")?
        .get(SHORTCODE_FIELD)?
        .as_str()
        .map(str::trim)
        .filter(|shortcode| !shortcode.is_empty())
        .map(str::to_owned)
}

pub(in crate::client) fn remember_sent_shortcode(key: &str, shortcode: &str) {
    if let Ok(mut shortcodes) = SENT_SHORTCODES_BY_KEY.current().write() {
        shortcodes.insert(key.to_owned(), shortcode.to_owned());
    }
}

/// The shortcode of the first sender whose reaction carries one.
pub(in crate::client) fn reaction_group_shortcode<'a>(
    key: &str,
    reactions: impl IntoIterator<Item = &'a ReactionInfo>,
) -> Option<String> {
    if !is_image_reaction_key(key) {
        return None;
    }
    let shortcodes_by_reaction_event_id = SHORTCODES_BY_REACTION_EVENT_ID.current();
    let by_event_id = shortcodes_by_reaction_event_id.read().ok()?;
    reactions
        .into_iter()
        .find_map(|reaction| match &reaction.status {
            ReactionStatus::RemoteToRemote(event_id) => by_event_id.get(event_id).cloned()?,
            ReactionStatus::LocalToRemote(_) | ReactionStatus::LocalToLocal(_) => {
                SENT_SHORTCODES_BY_KEY
                    .current()
                    .read()
                    .ok()?
                    .get(key)
                    .cloned()
            }
        })
}

fn unresolved_reaction_event_ids<'a>(
    items: impl IntoIterator<Item = &'a TimelineItem>,
) -> Vec<OwnedEventId> {
    let shortcodes_by_reaction_event_id = SHORTCODES_BY_REACTION_EVENT_ID.current();
    let Ok(by_event_id) = shortcodes_by_reaction_event_id.read() else {
        return Vec::new();
    };
    let pending_reaction_event_ids = PENDING_REACTION_EVENT_IDS.current();
    let mut pending = pending_reaction_event_ids
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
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
                    && pending.insert(event_id.clone())
                {
                    event_ids.push(event_id.clone());
                }
            }
        }
    }
    event_ids
}

fn resolved_shortcodes_of(room_id: &RoomId) -> watch::Sender<u64> {
    RESOLVED_SHORTCODES_BY_ROOM
        .current()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .entry(room_id.to_owned())
        .or_insert_with(|| watch::channel(0).0)
        .clone()
}

/// Changes whenever shortcodes looked up by [`resolve_reaction_shortcodes`]
/// in `room_id` are known.
pub(in crate::client) fn subscribe_to_resolved_shortcodes(
    room_id: &RoomId,
) -> watch::Receiver<u64> {
    resolved_shortcodes_of(room_id).subscribe()
}

/// Starts looking up the shortcodes of image reactions in `items` that haven't
/// been seen yet. Timeline updates don't wait for them: the projection shows
/// a reaction without its shortcode until
/// [`subscribe_to_resolved_shortcodes`] tells that it is known.
///
/// `closed` belongs to the timeline that shows `items`, which is bound to the
/// session of `room`: once it is cancelled, nothing is started and a lookup
/// under way is dropped without remembering anything, as the next session
/// may be using the cache by then.
pub(in crate::client) fn resolve_reaction_shortcodes<'a>(
    room: &Room,
    items: impl IntoIterator<Item = &'a TimelineItem>,
    closed: &CancellationToken,
) {
    if closed.is_cancelled() {
        return;
    }
    let event_ids = unresolved_reaction_event_ids(items);
    if event_ids.is_empty() {
        return;
    }
    // Taken before the lookup, so that what it finds is remembered by the
    // session that asked even once the next one has started.
    let shortcodes_generation = SHORTCODES_GENERATION.current();
    let pending_reaction_event_ids = PENDING_REACTION_EVENT_IDS.current();
    let shortcodes_by_reaction_event_id = SHORTCODES_BY_REACTION_EVENT_ID.current();
    let generation = *shortcodes_generation
        .read()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let room = room.clone();
    let closed = closed.clone();
    crate::client::session::registry::spawn(async move {
        let lookups = join_all(
            event_ids
                .iter()
                .map(|event_id| load_reaction_shortcode(&room, event_id)),
        );
        let resolved = tokio::select! {
            resolved = lookups => Some(resolved),
            () = closed.cancelled() => None,
        };
        let current_generation = shortcodes_generation
            .read()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        // Checked under the generation, which clearing the cache takes for
        // writing only after the session's timelines are closed.
        if *current_generation != generation {
            return;
        }
        let mut pending = pending_reaction_event_ids
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        for event_id in &event_ids {
            pending.remove(event_id);
        }
        drop(pending);
        let Some(resolved) = resolved.filter(|_| !closed.is_cancelled()) else {
            return;
        };
        // A failed lookup is remembered as "no shortcode" too: only the label
        // suffers, and asking again on every timeline update would only repeat
        // the failure.
        if let Ok(mut by_event_id) = shortcodes_by_reaction_event_id.write() {
            by_event_id.extend(event_ids.into_iter().zip(resolved));
        }
        drop(current_generation);
        resolved_shortcodes_of(room.room_id()).send_modify(|resolved| *resolved += 1);
    });
}

async fn load_reaction_shortcode(room: &Room, event_id: &EventId) -> Option<String> {
    let event = room.load_or_fetch_event(event_id, None).await.ok()?;
    let json = event.raw().deserialize_as::<serde_json::Value>().ok()?;
    shortcode_from_reaction_json(&json)
}

pub(in crate::client) fn clear_reaction_shortcodes(ended: &Session) {
    let shortcodes_generation = SHORTCODES_GENERATION.of(ended);
    let mut generation = shortcodes_generation
        .write()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    *generation += 1;
    PENDING_REACTION_EVENT_IDS
        .of(ended)
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clear();
    if let Ok(mut by_event_id) = SHORTCODES_BY_REACTION_EVENT_ID.of(ended).write() {
        by_event_id.clear();
    }
    if let Ok(mut sent) = SENT_SHORTCODES_BY_KEY.of(ended).write() {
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
        if let Ok(mut by_event_id) = SHORTCODES_BY_REACTION_EVENT_ID.current().write() {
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
