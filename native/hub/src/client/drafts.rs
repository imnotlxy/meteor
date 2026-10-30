//! Unsent composer drafts, kept per room and thread in the account's state
//! store, so they survive restarts and are wiped together with the store on
//! logout.
//!
//! Like Telegram, every room and thread has two independent drafts: the
//! message being written, stored through the SDK's `ComposerDraft` API, and
//! an uncommitted edit, stored as a custom value. Starting an edit therefore
//! never touches the message the user was writing.

use super::{rooms::push_room_summary_update, session::issuing_session_client, threads};
use crate::dto::{
    ComposerDraftData, ComposerDraftSlotData, ComposerDraftTargetData, ThreadEventPreviewData,
};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client, ComposerDraft, ComposerDraftType, Room,
    ruma::{EventId, OwnedEventId, RoomId},
};

/// Room list previews only show one line, so long drafts are cut short
/// instead of resending them with every summary update.
const DRAFT_PREVIEW_MAX_CHARS: usize = 160;

pub async fn load_composer_draft(
    room_id: &str,
    thread_root_event_id: Option<&str>,
    slot: ComposerDraftSlotData,
) -> HubResult<Option<ComposerDraftData>> {
    let room = draft_room(room_id).await?;
    let thread_root = parse_thread_root(thread_root_event_id)?;
    match slot {
        ComposerDraftSlotData::Message => {
            let draft = room
                .load_composer_draft(thread_root.as_deref())
                .await
                .map_err(|error| HubError::sdk("Failed to load draft", &error))?;
            Ok(draft.and_then(message_draft_data))
        }
        ComposerDraftSlotData::Edit => {
            load_edit_draft(
                &room.client(),
                &edit_draft_key(&room, thread_root.as_deref()),
            )
            .await
        }
    }
}

/// Stores `draft` in `slot`, or removes the stored one when the composer is
/// empty.
///
/// Unchanged drafts are not rewritten, so a debounced save that finds nothing
/// new doesn't rebuild the room's summary.
pub async fn save_composer_draft(
    room_id: &str,
    thread_root_event_id: Option<&str>,
    slot: ComposerDraftSlotData,
    draft: ComposerDraftData,
) -> HubResult<()> {
    let room = draft_room(room_id).await?;
    let thread_root = parse_thread_root(thread_root_event_id)?;
    let thread_root = thread_root.as_deref();
    match slot {
        ComposerDraftSlotData::Message => save_message_draft(&room, thread_root, draft).await,
        ComposerDraftSlotData::Edit => {
            save_edit_draft(&room.client(), &edit_draft_key(&room, thread_root), draft).await
        }
    }
}

async fn save_message_draft(
    room: &Room,
    thread_root: Option<&EventId>,
    draft: ComposerDraftData,
) -> HubResult<()> {
    let new_draft = sdk_draft(draft)?;
    let stored = room
        .load_composer_draft(thread_root)
        .await
        .map_err(|error| HubError::sdk("Failed to load draft", &error))?;
    if stored == new_draft {
        return Ok(());
    }
    match new_draft {
        Some(draft) => room.save_composer_draft(draft, thread_root).await,
        None => room.clear_composer_draft(thread_root).await,
    }
    .map_err(|error| HubError::sdk("Failed to save draft", &error))?;
    if thread_root.is_none() {
        push_room_summary_update(room.room_id().as_str()).await;
    }
    Ok(())
}

async fn load_edit_draft(client: &Client, key: &[u8]) -> HubResult<Option<ComposerDraftData>> {
    let stored = client
        .state_store()
        .get_custom_value(key)
        .await
        .map_err(|error| HubError::sdk("Failed to load edit draft", &error))?;
    // An unreadable value is treated like no edit at all rather than blocking
    // the composer; the next save replaces it.
    Ok(stored
        .and_then(|bytes| serde_json::from_slice::<ComposerDraftData>(&bytes).ok())
        .and_then(edit_draft_data))
}

async fn save_edit_draft(client: &Client, key: &[u8], draft: ComposerDraftData) -> HubResult<()> {
    let store = client.state_store();
    match edit_draft_value(draft)? {
        Some(value) => store
            .set_custom_value_no_read(key, value)
            .await
            .map_err(|error| HubError::sdk("Failed to save edit draft", &error)),
        None => store
            .remove_custom_value(key)
            .await
            .map(|_| ())
            .map_err(|error| HubError::sdk("Failed to save edit draft", &error)),
    }
}

/// The state store is per account, so the room and thread are all the key
/// needs; JSON keeps the parts from running into each other.
fn edit_draft_key(room: &Room, thread_root: Option<&EventId>) -> Vec<u8> {
    edit_draft_key_for(room.room_id(), thread_root)
}

fn edit_draft_key_for(room_id: &RoomId, thread_root: Option<&EventId>) -> Vec<u8> {
    serde_json::to_vec(&(
        "meteor.composer_edit_draft",
        room_id.as_str(),
        thread_root.map(EventId::as_str),
    ))
    .unwrap_or_default()
}

/// The bytes to store for an edit draft, or `None` to remove it.
fn edit_draft_value(data: ComposerDraftData) -> HubResult<Option<Vec<u8>>> {
    if data.plain_text.trim().is_empty() {
        return Ok(None);
    }
    let Some(ComposerDraftTargetData::Edit { event_id }) = &data.target else {
        return Err(HubError::invalid("An edit draft needs the edited message"));
    };
    parse_event_id(event_id)?;
    let data = ComposerDraftData {
        html_text: data.html_text.filter(|html| !html.trim().is_empty()),
        ..data
    };
    serde_json::to_vec(&data)
        .map(Some)
        .map_err(|error| HubError::invalid(format!("Invalid edit draft: {error}")))
}

fn edit_draft_data(data: ComposerDraftData) -> Option<ComposerDraftData> {
    let is_edit = matches!(&data.target, Some(ComposerDraftTargetData::Edit { event_id })
        if EventId::parse(event_id).is_ok());
    (is_edit && !data.plain_text.trim().is_empty()).then_some(data)
}

/// Resolves the message a draft replies to or edits when the timeline has not
/// loaded it, so the composer can still show who and what it refers to.
pub async fn room_event_preview(
    room_id: &str,
    event_id: &str,
) -> HubResult<Option<ThreadEventPreviewData>> {
    let room = draft_room(room_id).await?;
    let event_id = parse_event_id(event_id)?;
    let Ok(event) = room.load_or_fetch_event(&event_id, None).await else {
        return Ok(None);
    };
    Ok(threads::timeline_event_preview(&room, &event).await)
}

/// The main timeline's draft as shown in the room list.
pub(super) async fn room_draft_preview(room: &Room) -> Option<String> {
    let draft = room.load_composer_draft(None).await.ok().flatten()?;
    draft_preview(&message_draft_data(draft)?.plain_text)
}

fn draft_preview(plain_text: &str) -> Option<String> {
    let line = plain_text.split_whitespace().collect::<Vec<_>>().join(" ");
    if line.is_empty() {
        return None;
    }
    Some(line.chars().take(DRAFT_PREVIEW_MAX_CHARS).collect())
}

/// Drafts are bound to the session the command was issued in: a write sent
/// just before the account changed must not land in the next account.
async fn draft_room(room_id: &str) -> HubResult<Room> {
    let client = issuing_session_client().await?;
    let room_id = RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    client
        .get_room(&room_id)
        .ok_or_else(|| HubError::not_found("Room is not available"))
}

fn parse_event_id(event_id: &str) -> HubResult<OwnedEventId> {
    EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))
}

fn parse_thread_root(thread_root_event_id: Option<&str>) -> HubResult<Option<OwnedEventId>> {
    thread_root_event_id.map(parse_event_id).transpose()
}

/// Edits have their own slot, so an edit stored the SDK's way is not shown as
/// the message being written.
fn message_draft_data(draft: ComposerDraft) -> Option<ComposerDraftData> {
    let target = match draft.draft_type {
        ComposerDraftType::NewMessage => None,
        ComposerDraftType::Reply { event_id } => Some(ComposerDraftTargetData::Reply {
            event_id: event_id.to_string(),
        }),
        ComposerDraftType::Edit { .. } => return None,
    };
    Some(ComposerDraftData {
        plain_text: draft.plain_text,
        html_text: draft.html_text,
        target,
    })
}

/// `None` for an empty composer, whose draft is removed rather than stored.
fn sdk_draft(data: ComposerDraftData) -> HubResult<Option<ComposerDraft>> {
    if data.plain_text.trim().is_empty() {
        return Ok(None);
    }
    let draft_type = match data.target {
        None => ComposerDraftType::NewMessage,
        Some(ComposerDraftTargetData::Reply { event_id }) => ComposerDraftType::Reply {
            event_id: parse_event_id(&event_id)?,
        },
        Some(ComposerDraftTargetData::Edit { .. }) => {
            return Err(HubError::invalid("Edits are stored in the edit draft"));
        }
    };
    Ok(Some(ComposerDraft {
        plain_text: data.plain_text,
        html_text: data.html_text.filter(|html| !html.trim().is_empty()),
        draft_type,
        attachments: Vec::new(),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn data(plain_text: &str, target: Option<ComposerDraftTargetData>) -> ComposerDraftData {
        ComposerDraftData {
            plain_text: plain_text.to_owned(),
            html_text: Some("<b>hi</b>".to_owned()),
            target,
        }
    }

    fn reply(event_id: &str) -> Option<ComposerDraftTargetData> {
        Some(ComposerDraftTargetData::Reply {
            event_id: event_id.to_owned(),
        })
    }

    fn edit(event_id: &str) -> Option<ComposerDraftTargetData> {
        Some(ComposerDraftTargetData::Edit {
            event_id: event_id.to_owned(),
        })
    }

    fn stored(data: ComposerDraftData) -> Result<ComposerDraft, Box<dyn std::error::Error>> {
        sdk_draft(data)
            .map_err(|error| error.message)?
            .ok_or_else(|| "draft was dropped".into())
    }

    #[test]
    fn message_targets_survive_the_round_trip() -> TestResult {
        for target in [None, reply("$reply:localhost")] {
            let original = data("hi", target);
            assert_eq!(
                message_draft_data(stored(original.clone())?),
                Some(original)
            );
        }
        Ok(())
    }

    #[test]
    fn reply_target_is_stored_as_the_sdk_draft_type() -> TestResult {
        let draft = stored(data("hi", reply("$reply:localhost")))?;
        assert_eq!(
            draft.draft_type,
            ComposerDraftType::Reply {
                event_id: OwnedEventId::try_from("$reply:localhost")?
            }
        );
        assert_eq!(draft.html_text.as_deref(), Some("<b>hi</b>"));
        Ok(())
    }

    #[test]
    fn message_slot_holds_no_edits() -> TestResult {
        assert!(sdk_draft(data("hi", edit("$edit:localhost"))).is_err());
        let sdk_edit = ComposerDraft {
            plain_text: "hi".to_owned(),
            html_text: None,
            draft_type: ComposerDraftType::Edit {
                event_id: OwnedEventId::try_from("$edit:localhost")?,
            },
            attachments: Vec::new(),
        };
        assert_eq!(message_draft_data(sdk_edit), None);
        Ok(())
    }

    #[test]
    fn blank_composer_removes_the_draft() {
        assert_eq!(sdk_draft(data("  \n ", None)).ok(), Some(None));
        assert_eq!(sdk_draft(ComposerDraftData::default()).ok(), Some(None));
        assert_eq!(
            edit_draft_value(data(" ", edit("$edit:localhost"))).ok(),
            Some(None)
        );
    }

    #[test]
    fn invalid_target_is_rejected() {
        assert!(sdk_draft(data("hi", reply("not-an-event"))).is_err());
        assert!(edit_draft_value(data("hi", edit("not-an-event"))).is_err());
        assert!(edit_draft_value(data("hi", None)).is_err());
        assert!(edit_draft_value(data("hi", reply("$reply:localhost"))).is_err());
    }

    #[test]
    fn edit_draft_survives_the_round_trip() -> TestResult {
        let original = data("fixed", edit("$edit:localhost"));
        let bytes = edit_draft_value(original.clone())
            .map_err(|error| error.message)?
            .ok_or("edit draft was dropped")?;
        let parsed: ComposerDraftData = serde_json::from_slice(&bytes)?;
        assert_eq!(edit_draft_data(parsed), Some(original));
        Ok(())
    }

    #[test]
    fn edit_draft_keys_are_per_room_and_thread() -> TestResult {
        let room_a = RoomId::parse("!a:localhost")?;
        let room_b = RoomId::parse("!b:localhost")?;
        let thread = EventId::parse("$root:localhost")?;
        let keys = [
            edit_draft_key_for(&room_a, None),
            edit_draft_key_for(&room_a, Some(&thread)),
            edit_draft_key_for(&room_b, None),
            edit_draft_key_for(&room_b, Some(&thread)),
        ];
        for (index, key) in keys.iter().enumerate() {
            assert!(!key.is_empty());
            assert!(keys[index + 1..].iter().all(|other| other != key));
        }
        assert_eq!(keys[1], edit_draft_key_for(&room_a, Some(&thread)));
        Ok(())
    }

    #[test]
    fn draft_data_serializes_for_dart() -> TestResult {
        let json = serde_json::to_value(data("hi", edit("$edit:localhost")))?;
        assert_eq!(
            json,
            serde_json::json!({
                "plainText": "hi",
                "htmlText": "<b>hi</b>",
                "target": {"kind": "edit", "eventId": "$edit:localhost"},
            })
        );
        let parsed: ComposerDraftData = serde_json::from_value(json)?;
        assert_eq!(parsed, data("hi", edit("$edit:localhost")));
        Ok(())
    }

    #[test]
    fn preview_is_a_single_trimmed_line() {
        assert_eq!(
            draft_preview("  hello\n\nworld  ").as_deref(),
            Some("hello world")
        );
        assert_eq!(draft_preview(" \n "), None);
        let long = "x".repeat(DRAFT_PREVIEW_MAX_CHARS + 20);
        assert_eq!(
            draft_preview(&long).map(|preview| preview.chars().count()),
            Some(DRAFT_PREVIEW_MAX_CHARS)
        );
    }
}
