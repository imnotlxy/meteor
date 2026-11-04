//! Which messages make up a room's unread mention count, so the room's view
//! can lead the user to each of them.
//!
//! The count the room list shows is the SDK's: the events of the room's event
//! cache after the user's latest active read receipt whose push actions
//! highlight. The same events, picked by the same rule, are listed here, so
//! the list always matches that count and needs no request: reading one of
//! them moves the receipt past it, which drops it from both.
//!
//! An edit that adds a mention counts where the edit is, but shows on the
//! message it changed, so that message is listed in its place, once.

use crate::client::{
    rooms::list::unread_counts, rooms::lookup::joined_room, session::lifecycle::current_client,
};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Room,
    deserialized_responses::TimelineEvent,
    event_cache::RoomEventCache,
    ruma::{EventId, OwnedEventId, push::Action},
    serde_helpers::extract_thread_root,
};

/// The event IDs of the messages with the room's unread mentions, oldest
/// mention first.
pub async fn room_unread_mentions(room_id: &str) -> HubResult<Vec<String>> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    unread_mentions_of(&room).await
}

async fn unread_mentions_of(room: &Room) -> HubResult<Vec<String>> {
    // Also zero where the room list overrides the SDK's stale count.
    let (_, mention_count) = unread_counts(room, room.room_id().as_str()).await;
    if mention_count == 0 {
        return Ok(Vec::new());
    }
    let (event_cache, _drop_handles) = room
        .event_cache()
        .await
        .map_err(|error| HubError::sdk("Failed to read the room's events", &error))?;
    let events = event_cache
        .events()
        .await
        .map_err(|error| HubError::sdk("Failed to read the room's events", &error))?;
    let receipt = room
        .read_receipts()
        .latest_active
        .map(|receipt| receipt.event_id);
    // Like the SDK, everything counts when the receipt's event is not
    // loaded, and from its last occurrence otherwise.
    let unread_from = receipt
        .and_then(|receipt| {
            events
                .iter()
                .rposition(|event| event.event_id().as_ref() == Some(&receipt))
        })
        .map_or(0, |position| position + 1);
    let own_user_id = room.own_user_id();
    let mut targets: Vec<String> = Vec::new();
    for event in &events[unread_from..] {
        if event.sender().as_deref() == Some(own_user_id) || !is_unread_mention(event) {
            continue;
        }
        let target = match edited_event_id(event) {
            Some(original_id) => match edited_original(&event_cache, &events, &original_id).await {
                Some(original) if is_valid_edit(event, &original) => Some(original_id),
                _ => None,
            },
            None => event.event_id(),
        };
        if let Some(target) = target.map(|event_id| event_id.to_string())
            && !targets.contains(&target)
        {
            targets.push(target);
        }
    }
    Ok(targets)
}

/// Threads are counted apart from the room's main view, as the SDK does with
/// thread support on; a redacted mention has nothing left to show.
fn is_unread_mention(event: &TimelineEvent) -> bool {
    if extract_thread_root(event.raw()).is_some() || is_redacted(event) {
        return false;
    }
    event
        .push_actions()
        .is_some_and(|actions| actions.iter().any(Action::is_highlight))
}

fn is_redacted(event: &TimelineEvent) -> bool {
    event
        .raw()
        .get_field::<serde_json::Value>("unsigned")
        .ok()
        .flatten()
        .is_some_and(|unsigned| unsigned.get("redacted_because").is_some())
}

/// The event an edit (`m.replace`) replaces. An edit has no row of its own
/// in the timeline, so the message it changed is where its mention shows.
fn edited_event_id(event: &TimelineEvent) -> Option<OwnedEventId> {
    let relation = event
        .raw()
        .get_field::<serde_json::Value>("content")
        .ok()
        .flatten()?
        .get("m.relates_to")?
        .clone();
    if relation.get("rel_type")?.as_str()? != "m.replace" {
        return None;
    }
    OwnedEventId::try_from(relation.get("event_id")?.as_str()?).ok()
}

/// The edited event, from the loaded events or else the cache's store; no
/// request, as the list is only as complete as the count it backs.
async fn edited_original(
    event_cache: &RoomEventCache,
    events: &[TimelineEvent],
    original_id: &EventId,
) -> Option<TimelineEvent> {
    if let Some(original) = events
        .iter()
        .find(|event| event.event_id().as_deref() == Some(original_id))
    {
        return Some(original.clone());
    }
    event_cache.find_event(original_id).await.ok().flatten()
}

/// The spec's rules for applying an edit: same sender and type, and the
/// original is no edit itself. A message in a thread shows in the thread,
/// not in the room's main view, and a redacted one shows nothing to jump to.
fn is_valid_edit(edit: &TimelineEvent, original: &TimelineEvent) -> bool {
    let event_type = |event: &TimelineEvent| event.raw().get_field::<String>("type").ok().flatten();
    edit.sender().is_some()
        && edit.sender() == original.sender()
        && event_type(edit) == event_type(original)
        && edited_event_id(original).is_none()
        && extract_thread_root(original.raw()).is_none()
        && !is_redacted(original)
}

#[cfg(test)]
mod tests {
    use super::unread_mentions_of;
    use crate::client::testing::homeserver::{
        OWN_USER_ID, ROOM_ID, synced_client_with_ephemeral, text_event,
    };
    use matrix_sdk::{Room, ruma::RoomId};
    use serde_json::{Value, json};

    fn other(event_id: &str, body: &str, timestamp: u64) -> Value {
        let mut event = text_event(event_id, body, timestamp);
        event["sender"] = json!("@other:localhost");
        event
    }

    fn mentioning_me(mut event: Value) -> Value {
        event["content"]["m.mentions"] = json!({ "user_ids": [OWN_USER_ID] });
        event
    }

    fn in_thread(mut event: Value, root: &str) -> Value {
        event["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": root });
        event
    }

    fn edit_of(mut event: Value, original: &str) -> Value {
        event["content"]["m.relates_to"] = json!({ "rel_type": "m.replace", "event_id": original });
        event["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": "edited" });
        event
    }

    fn read_receipt(event_id: &str) -> Value {
        json!({
            "type": "m.receipt",
            "content": { event_id: { "m.read": { OWN_USER_ID: { "ts": 1 } } } },
        })
    }

    async fn room_with(events: Vec<Value>, ephemeral: Vec<Value>) -> Room {
        let client =
            synced_client_with_ephemeral(events, ephemeral, || json!({ "chunk": [] })).await;
        match RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        {
            Some(room) => room,
            None => panic!("the synced room is missing"),
        }
    }

    async fn mentions(room: &Room) -> Vec<String> {
        match unread_mentions_of(room).await {
            Ok(mentions) => mentions,
            Err(error) => panic!("listing the mentions failed: {error:?}"),
        }
    }

    #[tokio::test(flavor = "current_thread")]
    async fn lists_the_mentions_after_the_read_receipt_oldest_first() {
        let room = room_with(
            vec![
                mentioning_me(other("$read", "already read, me", 10)),
                other("$receipt", "read up to here", 11),
                mentioning_me(other("$first", "hi me", 12)),
                other("$plain", "hello there", 13),
                mentioning_me(other("$second", "me again", 14)),
            ],
            vec![read_receipt("$receipt")],
        )
        .await;

        assert_eq!(mentions(&room).await, ["$first", "$second"]);
        assert_eq!(room.num_unread_mentions(), 2);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn leaves_out_thread_replies_and_own_messages() {
        let room = room_with(
            vec![
                other("$root", "a thread", 10),
                in_thread(
                    mentioning_me(other("$reply", "me in a thread", 11)),
                    "$root",
                ),
                mentioning_me(text_event("$own", "note to me", 12)),
                mentioning_me(other("$main", "me in the room", 13)),
            ],
            vec![read_receipt("$root")],
        )
        .await;

        assert_eq!(mentions(&room).await, ["$main"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn nothing_is_unread_after_reading_the_newest_message() {
        let room = room_with(
            vec![
                mentioning_me(other("$mention", "hi me", 10)),
                other("$newest", "bye", 11),
            ],
            vec![read_receipt("$newest")],
        )
        .await;

        assert!(mentions(&room).await.is_empty());
    }

    #[tokio::test(flavor = "current_thread")]
    async fn an_edit_adding_a_mention_leads_to_the_message_it_changed() {
        let room = room_with(
            vec![
                other("$original", "hello", 10),
                other("$receipt", "read up to here", 11),
                mentioning_me(other("$plain_mention", "hi me", 12)),
                mentioning_me(edit_of(other("$edit", "hello me", 13), "$original")),
                mentioning_me(edit_of(other("$edit_again", "hello me!", 14), "$original")),
                mentioning_me(edit_of(
                    other("$edit_mention", "hi me!", 15),
                    "$plain_mention",
                )),
            ],
            vec![read_receipt("$receipt")],
        )
        .await;

        assert_eq!(mentions(&room).await, ["$plain_mention", "$original"]);
        assert_eq!(room.num_unread_mentions(), 4);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn leaves_out_edits_that_could_not_apply() {
        let mut someone_else = edit_of(other("$foreign_edit", "hello me", 13), "$original");
        someone_else["sender"] = json!("@third:localhost");
        let room = room_with(
            vec![
                other("$original", "hello", 10),
                other("$root", "a thread", 11),
                in_thread(other("$in_thread", "in a thread", 12), "$root"),
                mentioning_me(someone_else),
                mentioning_me(edit_of(
                    other("$thread_edit", "me in a thread", 14),
                    "$in_thread",
                )),
                mentioning_me(edit_of(other("$lost_edit", "hi me", 15), "$not_loaded")),
            ],
            vec![read_receipt("$in_thread")],
        )
        .await;

        assert!(mentions(&room).await.is_empty());
        assert_eq!(room.num_unread_mentions(), 3);
    }
}
