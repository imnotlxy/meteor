//! Who deleted a message, and why.
//!
//! The SDK timeline drops the JSON of an event it redacts live, and with it
//! the `redacted_because` that names the deleter. The event cache keeps the
//! redacted event together with it, so it is looked up there ahead of each
//! projection and remembered by event id, which lets the synchronous
//! projection describe the deletion.

use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use crate::dto::ChatRedactionData;
use futures_util::future::join_all;
use matrix_sdk::{
    Room,
    ruma::{EventId, OwnedEventId, OwnedUserId, UserId},
};
use matrix_sdk_ui::timeline::{EventTimelineItem, TimelineItem};
use std::{
    collections::{HashMap, HashSet},
    sync::RwLock,
    time::{Duration, Instant},
};

#[derive(Clone, Debug, PartialEq)]
struct Redaction {
    redacted_by_id: OwnedUserId,
    /// Looked up again before each projection, so a deleter whose membership
    /// loads later or who changes their name is shown as they are now;
    /// `None` until their membership is known.
    redacted_by_name: Option<String>,
    reason: Option<String>,
}

#[derive(Clone, Debug)]
enum Entry {
    Known(Redaction),
    /// The redacted event could not be loaded, e.g. while offline. Asked for
    /// again once `retry_at` has passed, not on every timeline update, which
    /// would hold them all up.
    Failed {
        retry_at: Instant,
        attempts: u32,
    },
}

const FIRST_RETRY_DELAY: Duration = Duration::from_secs(30);
const MAX_RETRY_DELAY: Duration = Duration::from_secs(10 * 60);

/// Doubles from [`FIRST_RETRY_DELAY`] up to [`MAX_RETRY_DELAY`].
fn retry_delay(attempts: u32) -> Duration {
    FIRST_RETRY_DELAY
        .saturating_mul(1 << attempts.saturating_sub(1).min(16))
        .min(MAX_RETRY_DELAY)
}

static REDACTIONS_BY_EVENT_ID: SessionLocal<RwLock<HashMap<OwnedEventId, Entry>>> =
    SessionLocal::new(|| RwLock::new(HashMap::new()));

/// The sender and reason of the redaction in an event's
/// `unsigned.redacted_because`.
pub(in crate::client) fn redacted_because_from_event_json(
    event: &serde_json::Value,
) -> Option<(OwnedUserId, Option<String>)> {
    let redaction = event.get("unsigned")?.get("redacted_because")?;
    let sender = UserId::parse(redaction.get("sender")?.as_str()?).ok()?;
    let reason = redaction
        .get("content")
        .and_then(|content| content.get("reason"))
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|reason| !reason.is_empty())
        .map(str::to_owned);
    Some((sender, reason))
}

/// How the projection describes a deleted message.
pub(in crate::client) fn chat_redaction(
    event: &EventTimelineItem,
    own_user_id: &UserId,
) -> ChatRedactionData {
    let redaction = event.event_id().and_then(|event_id| {
        match REDACTIONS_BY_EVENT_ID
            .current()
            .read()
            .ok()?
            .get(event_id)?
        {
            Entry::Known(redaction) => Some(redaction.clone()),
            Entry::Failed { .. } => None,
        }
    });
    match redaction {
        Some(redaction) => ChatRedactionData {
            is_redacted_by_me: redaction.redacted_by_id == own_user_id,
            redacted_by_name: Some(
                redaction
                    .redacted_by_name
                    .unwrap_or_else(|| redaction.redacted_by_id.to_string()),
            ),
            redacted_by_id: Some(redaction.redacted_by_id.to_string()),
            reason: redaction.reason,
        },
        None => ChatRedactionData {
            redacted_by_id: None,
            redacted_by_name: None,
            is_redacted_by_me: false,
            reason: None,
        },
    }
}

/// What a resolve pass works on: the redacted events in `items` whose
/// redaction is still to be loaded, and those already known, whose deleter's
/// name is looked up afresh.
struct Pending<'a> {
    to_load: Vec<(&'a EventTimelineItem, u32)>,
    known: Vec<(OwnedEventId, Redaction)>,
}

fn pending_redactions<'a>(
    items: impl IntoIterator<Item = &'a TimelineItem>,
    now: Instant,
) -> Pending<'a> {
    let mut pending = Pending {
        to_load: Vec::new(),
        known: Vec::new(),
    };
    let redactions_by_event_id = REDACTIONS_BY_EVENT_ID.current();
    let Ok(by_event_id) = redactions_by_event_id.read() else {
        return pending;
    };
    let mut seen = HashSet::new();
    for event in items
        .into_iter()
        .filter_map(TimelineItem::as_event)
        .filter(|event| event.content().is_redacted())
    {
        let Some(event_id) = event.event_id() else {
            continue;
        };
        if !seen.insert(event_id.to_owned()) {
            continue;
        }
        match by_event_id.get(event_id) {
            None => pending.to_load.push((event, 0)),
            Some(Entry::Failed { retry_at, attempts }) if *retry_at <= now => {
                pending.to_load.push((event, *attempts));
            }
            Some(Entry::Failed { .. }) => {}
            Some(Entry::Known(redaction)) => {
                pending.known.push((event_id.to_owned(), redaction.clone()));
            }
        }
    }
    pending
}

/// Loads who deleted the redacted messages in `items` and why, and refreshes
/// the deleters' names, so the projection that follows can name them.
/// Returns the ids of the events whose description changed.
pub(in crate::client) async fn resolve_redactions<'a>(
    room: &Room,
    items: impl IntoIterator<Item = &'a TimelineItem>,
) -> HashSet<OwnedEventId> {
    let now = Instant::now();
    let Pending { to_load, known } = pending_redactions(items, now);
    if to_load.is_empty() && known.is_empty() {
        return HashSet::new();
    }
    let loaded = join_all(
        to_load
            .iter()
            .map(|(event, _)| load_redacted_because_of(room, event)),
    )
    .await;

    let deleters: HashSet<OwnedUserId> = known
        .iter()
        .map(|(_, redaction)| redaction.redacted_by_id.clone())
        .chain(loaded.iter().filter_map(|loaded| match loaded {
            Loaded::Found(redacted_by_id, _) => Some(redacted_by_id.clone()),
            Loaded::NotYet | Loaded::Failed => None,
        }))
        .collect();
    let names: HashMap<OwnedUserId, Option<String>> =
        join_all(deleters.into_iter().map(|user_id| async move {
            let name = member_display_name(room, &user_id).await;
            (user_id, name)
        }))
        .await
        .into_iter()
        .collect();
    let name_of = |user_id: &UserId| names.get(user_id).cloned().flatten();

    let mut changed = HashSet::new();
    let redactions_by_event_id = REDACTIONS_BY_EVENT_ID.current();
    let Ok(mut by_event_id) = redactions_by_event_id.write() else {
        return changed;
    };
    for ((event, attempts), loaded) in to_load.iter().zip(loaded) {
        let Some(event_id) = event.event_id() else {
            continue;
        };
        let entry = match loaded {
            Loaded::Found(redacted_by_id, reason) => {
                changed.insert(event_id.to_owned());
                Entry::Known(Redaction {
                    redacted_by_name: name_of(&redacted_by_id),
                    redacted_by_id,
                    reason,
                })
            }
            // The event cache may not have applied a redaction the timeline
            // already shows; the next update asks again.
            Loaded::NotYet => continue,
            Loaded::Failed => {
                let attempts = attempts.saturating_add(1);
                Entry::Failed {
                    retry_at: now + retry_delay(attempts),
                    attempts,
                }
            }
        };
        by_event_id.insert(event_id.to_owned(), entry);
    }
    for (event_id, redaction) in known {
        let redacted_by_name = name_of(&redaction.redacted_by_id);
        if redacted_by_name != redaction.redacted_by_name {
            changed.insert(event_id.clone());
            by_event_id.insert(
                event_id,
                Entry::Known(Redaction {
                    redacted_by_name,
                    ..redaction
                }),
            );
        }
    }
    changed
}

enum Loaded {
    Found(OwnedUserId, Option<String>),
    NotYet,
    Failed,
}

async fn load_redacted_because_of(room: &Room, event: &EventTimelineItem) -> Loaded {
    if let Some((sender, reason)) = event
        .original_json()
        .and_then(|raw| raw.deserialize_as::<serde_json::Value>().ok())
        .as_ref()
        .and_then(redacted_because_from_event_json)
    {
        return Loaded::Found(sender, reason);
    }
    let Some(event_id) = event.event_id() else {
        return Loaded::NotYet;
    };
    match load_redacted_because(room, event_id).await {
        Ok(Some((sender, reason))) => Loaded::Found(sender, reason),
        Ok(None) => Loaded::NotYet,
        Err(()) => Loaded::Failed,
    }
}

async fn member_display_name(room: &Room, user_id: &UserId) -> Option<String> {
    let member = room.get_member_no_sync(user_id).await.ok()??;
    Some(member.display_name().unwrap_or(user_id.as_str()).to_owned())
}

async fn load_redacted_because(
    room: &Room,
    event_id: &EventId,
) -> Result<Option<(OwnedUserId, Option<String>)>, ()> {
    let event = room
        .load_or_fetch_event(event_id, None)
        .await
        .map_err(|_| ())?;
    let json = event
        .raw()
        .deserialize_as::<serde_json::Value>()
        .map_err(|_| ())?;
    Ok(redacted_because_from_event_json(&json))
}

pub(in crate::client) fn clear_redactions(ended: &Session) {
    if let Ok(mut by_event_id) = REDACTIONS_BY_EVENT_ID.of(ended).write() {
        by_event_id.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::redacted_because_from_event_json;
    use crate::client::testing::homeserver::{OWN_USER_ID, ROOM_ID, synced_client, text_event};
    use crate::client::timeline::track_live_timeline_for_test;
    use crate::dto::ChatRedactionData;
    use matrix_sdk::ruma::RoomId;
    use serde_json::{Value, json};

    fn member(user_id: &str, display_name: &str, timestamp: u64) -> Value {
        json!({
            "type": "m.room.member",
            "state_key": user_id,
            "sender": user_id,
            "event_id": format!("$member-{display_name}"),
            "origin_server_ts": timestamp,
            "content": { "membership": "join", "displayname": display_name },
        })
    }

    fn redaction(event_id: &str, sender: &str, redacts: &str, reason: Option<&str>) -> Value {
        let mut content = json!({ "redacts": redacts });
        if let Some(reason) = reason {
            content["reason"] = json!(reason);
        }
        json!({
            "type": "m.room.redaction",
            "sender": sender,
            "event_id": event_id,
            "origin_server_ts": 50,
            "redacts": redacts,
            "content": content,
        })
    }

    #[tokio::test(flavor = "current_thread")]
    async fn deleted_messages_name_who_deleted_them_and_why() {
        let mut others_message = text_event("$theirs", "from Bob", 30);
        others_message["sender"] = json!("@bob:localhost");
        let mut admin_deleted = json!({
            "type": "m.room.message",
            "sender": "@bob:localhost",
            "event_id": "$moderated",
            "origin_server_ts": 31,
            "content": {},
        });
        admin_deleted["unsigned"] = json!({ "redacted_because":
            redaction("$moderation", "@carol:localhost", "$moderated", Some("Off topic"))
        });
        let timeline = vec![
            member("@bob:localhost", "Bob", 10),
            member("@carol:localhost", "Carol", 11),
            text_event("$mine", "from me", 20),
            others_message,
            admin_deleted,
            redaction("$unsend", OWN_USER_ID, "$mine", None),
            redaction("$retract", "@bob:localhost", "$theirs", None),
        ];
        let client = synced_client(timeline, || json!({ "chunk": [], "start": "p0" })).await;
        let Some(room) = RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the synced room is missing");
        };
        let room_timeline = track_live_timeline_for_test(&room).await;
        room_timeline.flush_projection().await;

        let messages = room_timeline.messages.read().await;
        let redaction_of = |event_id: &str| {
            let Some(message) = messages
                .iter()
                .find(|message| message.event_id.as_deref() == Some(event_id))
            else {
                panic!("{event_id} should be projected");
            };
            assert!(message.is_system && message.body.is_empty());
            message.redaction.clone()
        };
        assert_eq!(
            redaction_of("$mine"),
            Some(ChatRedactionData {
                redacted_by_id: Some(OWN_USER_ID.to_owned()),
                redacted_by_name: Some(OWN_USER_ID.to_owned()),
                is_redacted_by_me: true,
                reason: None,
            })
        );
        assert_eq!(
            redaction_of("$theirs"),
            Some(ChatRedactionData {
                redacted_by_id: Some("@bob:localhost".to_owned()),
                redacted_by_name: Some("Bob".to_owned()),
                is_redacted_by_me: false,
                reason: None,
            })
        );
        assert_eq!(
            redaction_of("$moderated"),
            Some(ChatRedactionData {
                redacted_by_id: Some("@carol:localhost".to_owned()),
                redacted_by_name: Some("Carol".to_owned()),
                is_redacted_by_me: false,
                reason: Some("Off topic".to_owned()),
            })
        );
    }

    #[test]
    fn failed_loads_back_off_up_to_a_bound() {
        use super::{MAX_RETRY_DELAY, retry_delay};
        use std::time::Duration;
        assert_eq!(retry_delay(1), Duration::from_secs(30));
        assert_eq!(retry_delay(2), Duration::from_secs(60));
        assert_eq!(retry_delay(5), Duration::from_secs(8 * 60));
        assert_eq!(retry_delay(6), MAX_RETRY_DELAY);
        assert_eq!(retry_delay(u32::MAX), MAX_RETRY_DELAY);
    }

    #[test]
    fn reads_the_deleter_and_reason() {
        let event = json!({
            "unsigned": { "redacted_because": {
                "type": "m.room.redaction",
                "sender": "@admin:localhost",
                "content": { "reason": " spam " },
            } },
        });
        let Some((sender, reason)) = redacted_because_from_event_json(&event) else {
            panic!("the redaction should be read");
        };
        assert_eq!(sender, "@admin:localhost");
        assert_eq!(reason.as_deref(), Some("spam"));
    }

    #[test]
    fn a_blank_reason_is_no_reason() {
        let event = json!({
            "unsigned": { "redacted_because": {
                "sender": "@me:localhost",
                "content": { "reason": "  " },
            } },
        });
        assert_eq!(
            redacted_because_from_event_json(&event).and_then(|(_, reason)| reason),
            None
        );
    }

    #[test]
    fn events_without_a_redaction_have_none() {
        assert_eq!(
            redacted_because_from_event_json(&json!({ "unsigned": {} })),
            None
        );
        let invalid_sender = json!({ "unsigned": { "redacted_because": { "sender": "nobody" } } });
        assert_eq!(redacted_because_from_event_json(&invalid_sender), None);
    }
}
