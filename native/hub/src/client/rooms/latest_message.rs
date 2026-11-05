//! Derives the room list preview (latest message) for a room.
//!
//! The preview and its timestamp double as the room list sort key, so they
//! must match what the chat room timeline shows as its last message. Otherwise
//! opening a room swaps the preview and reorders the list. When a timeline is
//! open its last visible message is used directly; otherwise the room event
//! cache is scanned with the same visibility rules as the timeline projection,
//! and the SDK `latest_event` is only a fallback for rooms without cached events.

use crate::client::messages::content::{
    MediaPreviewHints, poll_start_question, room_preview_from_msgtype, sticker_preview,
};
use crate::client::rooms::emptied_previews::{kept_preview, remember_shown_preview};
use crate::client::timeline::cached_last_message;
use crate::client::timeline::room_events::{RoomEventDraft, sync_state_event};
use crate::client::timeline::unknown_msgtypes;
use crate::dto::{MessagePreviewData, RoomMessageBriefData};
use matrix_sdk::{
    Room, check_validity_of_replacement_events,
    deserialized_responses::{RawSyncOrStrippedState, TimelineEvent},
    latest_events::LatestEventValue,
    ruma::{
        MilliSecondsSinceUnixEpoch, OwnedEventId, UserId,
        events::{
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
            room::{
                member::RoomMemberEventContent,
                message::{MessageType, OriginalSyncRoomMessageEvent, Relation},
                redaction::SyncRoomRedactionEvent,
            },
        },
        push::Action,
    },
};
use std::collections::{HashMap, HashSet};

struct LatestVisibleEvent {
    event_id: Option<String>,
    preview: LatestPreview,
    sender_id: String,
    timestamp_millis: i64,
    is_highlighted: bool,
    is_replacement: bool,
}

enum LatestPreview {
    Message(MessagePreviewData),
    /// Names the sender, whose display name is only resolved for the event
    /// that ends up shown.
    RoomEvent(RoomEventDraft),
}

/// Reverse-scan state mirroring how the timeline folds edits and redactions
/// into their targets: scanning newest-first, an edit or redaction is met
/// before the event it applies to.
#[derive(Default)]
struct ScanState {
    /// Newest first. Which of them the timeline applies is only known once
    /// the original, and with it its sender, is reached.
    edits_by_target: HashMap<OwnedEventId, Vec<TimelineEvent>>,
    redacted_event_ids: HashSet<OwnedEventId>,
}

pub(in crate::client) async fn build_last_message(
    room: &Room,
    room_id: &str,
) -> Option<RoomMessageBriefData> {
    let message = current_last_message(room, room_id).await;
    if let Some(message) = &message {
        remember_shown_preview(room_id, message);
    }
    message
}

async fn current_last_message(room: &Room, room_id: &str) -> Option<RoomMessageBriefData> {
    if let Some(message) = build_last_message_from_timeline_cache(room_id).await {
        return Some(message);
    }

    let latest = room.latest_event();
    if let LatestEventValue::LocalIsSending(_)
    | LatestEventValue::LocalHasBeenSent { .. }
    | LatestEventValue::LocalCannotBeSent(_) = latest
    {
        return Some(local_echo_brief(room).await);
    }

    let scan = scan_event_cache(room).await;
    if let Some(visible) = scan.visible {
        return Some(brief_from_visible_event(visible, room).await);
    }

    let from_sdk = match latest {
        LatestEventValue::Remote(event) => visible_event_from_sdk_latest(&event),
        LatestEventValue::RemoteInvite {
            inviter, timestamp, ..
        } => {
            let timestamp = invite_timestamp(room).await.unwrap_or(timestamp);
            return Some(invite_brief(inviter.as_deref(), timestamp.get().into()));
        }
        LatestEventValue::None
        | LatestEventValue::LocalIsSending(_)
        | LatestEventValue::LocalHasBeenSent { .. }
        | LatestEventValue::LocalCannotBeSent(_) => None,
    };
    match from_sdk.or(scan.unresolved_edit) {
        Some(visible) => Some(brief_from_visible_event(visible, room).await),
        None => kept_preview(room, room_id, &scan.redacted_event_ids).await,
    }
}

/// The SDK reads an invite as stripped state, which has no
/// `origin_server_ts`, and stamps it with the time it was synced, so after a
/// fresh login every invite would look new. Servers still send the timestamp
/// with the invite, and the store keeps it in the raw event.
async fn invite_timestamp(room: &Room) -> Option<MilliSecondsSinceUnixEpoch> {
    let member = room
        .get_state_event_static_for_key::<RoomMemberEventContent, _>(room.own_user_id())
        .await
        .ok()??;
    let timestamp = match member {
        RawSyncOrStrippedState::Stripped(raw) => raw.get_field("origin_server_ts"),
        RawSyncOrStrippedState::Sync(raw) => raw.get_field("origin_server_ts"),
    };
    timestamp.ok().flatten()
}

/// Dart words an invite from `preview` and `is_system`, so an invite whose
/// inviter is unknown has no sender at all rather than a made-up one.
fn invite_brief(inviter: Option<&UserId>, timestamp_millis: i64) -> RoomMessageBriefData {
    let sender_id = inviter.map(UserId::to_string).unwrap_or_default();
    RoomMessageBriefData {
        event_id: None,
        preview: MessagePreviewData::Invitation,
        timestamp_millis,
        sender_id: sender_id.clone(),
        sender_name: sender_id,
        sender_avatar_url: None,
        is_own_message: false,
        is_system: true,
        is_mention: false,
        is_replacement: false,
    }
}

async fn local_echo_brief(room: &Room) -> RoomMessageBriefData {
    let timestamp_millis = room
        .latest_event_timestamp()
        .map(|t| t.get().into())
        .unwrap_or(0);
    let own_user_id = room.own_user_id().to_string();
    let (sender_name, sender_avatar_url) = sender_name_and_avatar(room, &own_user_id).await;
    RoomMessageBriefData {
        event_id: None,
        preview: MessagePreviewData::Sending,
        timestamp_millis,
        sender_id: own_user_id,
        sender_name,
        sender_avatar_url,
        is_own_message: true,
        is_system: false,
        is_mention: false,
        is_replacement: false,
    }
}

async fn build_last_message_from_timeline_cache(room_id: &str) -> Option<RoomMessageBriefData> {
    let latest_message = cached_last_message(room_id).await?;
    Some(RoomMessageBriefData {
        event_id: latest_message.event_id.clone(),
        preview: latest_message.preview.clone(),
        timestamp_millis: latest_message.timestamp_millis,
        sender_id: latest_message.sender_id.clone(),
        sender_name: latest_message.sender_name.clone(),
        sender_avatar_url: latest_message.sender_avatar_url.clone(),
        is_own_message: latest_message.is_me,
        is_system: latest_message.is_system,
        is_mention: latest_message.is_highlighted,
        is_replacement: false,
    })
}

#[derive(Default)]
struct EventCacheScan {
    visible: Option<LatestVisibleEvent>,
    /// Stands in when nothing cached is visible but an edit is, whose
    /// original is not cached: until the original arrives the edit cannot be
    /// checked, so the room shows the generic preview rather than nothing.
    unresolved_edit: Option<LatestVisibleEvent>,
    redacted_event_ids: HashSet<OwnedEventId>,
}

pub(super) async fn event_cache_shows_a_message(room: &Room) -> bool {
    scan_event_cache(room).await.visible.is_some()
}

async fn scan_event_cache(room: &Room) -> EventCacheScan {
    let Ok((event_cache, _drop_handles)) = room.event_cache().await else {
        return EventCacheScan::default();
    };
    let mut scan_state = ScanState::default();
    let visible = event_cache
        .rfind_map_event_in_memory_by(|event| latest_visible_event(event, &mut scan_state))
        .await
        .ok()
        .flatten();
    EventCacheScan {
        unresolved_edit: visible
            .is_none()
            .then(|| scan_state.newest_unresolved_edit())
            .flatten(),
        visible,
        redacted_event_ids: scan_state.redacted_event_ids,
    }
}

impl ScanState {
    fn newest_unresolved_edit(&self) -> Option<LatestVisibleEvent> {
        let (target, edit) = self
            .edits_by_target
            .iter()
            .filter(|(target, _)| !self.redacted_event_ids.contains(*target))
            .filter_map(|(target, edits)| Some((target, edits.first()?)))
            .max_by_key(|(_, edit)| event_timestamp_millis(edit))?;
        Some(LatestVisibleEvent {
            event_id: Some(target.to_string()),
            preview: LatestPreview::Message(MessagePreviewData::Message),
            sender_id: edit.sender()?.to_string(),
            timestamp_millis: event_timestamp_millis(edit),
            is_highlighted: is_highlighted(edit),
            is_replacement: true,
        })
    }
}

/// The SDK may hand back the edit event itself as the latest event; the
/// timeline would instead show the edited original, so fold the edit in here.
/// Only the edit's own timestamp is at hand, so the result is flagged as a
/// replacement rather than passed off as the original.
fn visible_event_from_sdk_latest(event: &TimelineEvent) -> Option<LatestVisibleEvent> {
    if let Some(visible) = latest_visible_event(event, &mut ScanState::default()) {
        return Some(visible);
    }
    let (edited_event_id, edited_msgtype) = replacement_of(event)?;
    // Edits keep the msgtype of their original, which is hidden as well.
    if unknown_msgtypes::hides(&edited_msgtype) {
        return None;
    }
    Some(LatestVisibleEvent {
        event_id: Some(edited_event_id.to_string()),
        preview: LatestPreview::Message(room_preview_from_msgtype(
            &edited_msgtype,
            true,
            &MediaPreviewHints::for_event(event.raw(), Some(event.raw())),
        )),
        sender_id: event.sender()?.to_string(),
        timestamp_millis: event_timestamp_millis(event),
        is_highlighted: is_highlighted(event),
        is_replacement: true,
    })
}

/// The event an edit replaces, and the content it replaces it with.
fn replacement_of(edit: &TimelineEvent) -> Option<(OwnedEventId, MessageType)> {
    let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(message),
    )) = edit.raw().deserialize().ok()?
    else {
        return None;
    };
    match message.content.relates_to? {
        Relation::Replacement(replacement) => {
            Some((replacement.event_id, replacement.new_content.msgtype))
        }
        _ => None,
    }
}

async fn brief_from_visible_event(event: LatestVisibleEvent, room: &Room) -> RoomMessageBriefData {
    let (sender_name, sender_avatar_url) = sender_name_and_avatar(room, &event.sender_id).await;
    let own_user_id = room.own_user_id().as_str();
    let (preview, is_system) = match event.preview {
        LatestPreview::Message(preview) => (preview, false),
        LatestPreview::RoomEvent(draft) => (
            MessagePreviewData::RoomEvent {
                event: draft.into_data(&event.sender_id, sender_name.clone(), own_user_id),
            },
            true,
        ),
    };
    RoomMessageBriefData {
        event_id: event.event_id,
        preview,
        timestamp_millis: event.timestamp_millis,
        is_own_message: event.sender_id == own_user_id,
        sender_id: event.sender_id,
        sender_name,
        sender_avatar_url,
        is_system,
        is_mention: event.is_highlighted,
        is_replacement: event.is_replacement,
    }
}

/// Mirrors `timeline_item_is_visible_message` / `timeline_item_to_chat_message`
/// for raw cached events so the room list agrees with the open timeline.
fn latest_visible_event(
    event: &TimelineEvent,
    scan_state: &mut ScanState,
) -> Option<LatestVisibleEvent> {
    // Whatever the original turns out to be, its edits are resolved by
    // reaching it.
    let edits = event
        .event_id()
        .and_then(|event_id| scan_state.edits_by_target.remove(&event_id))
        .unwrap_or_default();
    let sender_id = event.sender()?.to_string();
    let timestamp_millis = event_timestamp_millis(event);

    let preview = if event.kind.is_utd() {
        LatestPreview::Message(MessagePreviewData::UnableToDecrypt)
    } else {
        match event.raw().deserialize().ok()? {
            AnySyncTimelineEvent::MessageLike(message_like) => LatestPreview::Message(
                visible_message_like_content(event, message_like, edits, scan_state)?,
            ),
            AnySyncTimelineEvent::State(state) => {
                LatestPreview::RoomEvent(sync_state_event(state)?)
            }
        }
    };

    Some(LatestVisibleEvent {
        event_id: event.event_id().map(|event_id| event_id.to_string()),
        preview,
        sender_id,
        timestamp_millis,
        is_highlighted: is_highlighted(event),
        is_replacement: false,
    })
}

/// The same per-event check the SDK timeline uses for
/// `EventTimelineItem::is_highlighted`, evaluated by the SDK against the
/// user's push rules when the event was synced.
fn is_highlighted(event: &TimelineEvent) -> bool {
    event
        .push_actions()
        .is_some_and(|actions| actions.iter().any(Action::is_highlight))
}

fn visible_message_like_content(
    event: &TimelineEvent,
    message_like: AnySyncMessageLikeEvent,
    edits: Vec<TimelineEvent>,
    scan_state: &mut ScanState,
) -> Option<MessagePreviewData> {
    match message_like {
        AnySyncMessageLikeEvent::RoomMessage(SyncMessageLikeEvent::Original(message)) => {
            visible_room_message_content(event, message, edits, scan_state)
        }
        AnySyncMessageLikeEvent::Sticker(SyncMessageLikeEvent::Original(sticker)) => {
            (!scan_state.redacted_event_ids.contains(&sticker.event_id))
                .then(|| sticker_preview(&sticker.content))
        }
        AnySyncMessageLikeEvent::RoomRedaction(SyncRoomRedactionEvent::Original(redaction)) => {
            if let Some(redacts) = redaction.redacts.or(redaction.content.redacts) {
                scan_state.redacted_event_ids.insert(redacts);
            }
            None
        }
        other => poll_start_question(&other)
            .filter(|_| !scan_state.redacted_event_ids.contains(other.event_id()))
            .map(|question| MessagePreviewData::Poll { question }),
    }
}

fn visible_room_message_content(
    event: &TimelineEvent,
    message: OriginalSyncRoomMessageEvent,
    edits: Vec<TimelineEvent>,
    scan_state: &mut ScanState,
) -> Option<MessagePreviewData> {
    if scan_state.redacted_event_ids.contains(&message.event_id) {
        return None;
    }
    match message.content.relates_to {
        Some(Relation::Replacement(replacement)) => {
            scan_state
                .edits_by_target
                .entry(replacement.event_id)
                .or_default()
                .push(event.clone());
            return None;
        }
        // Hidden from the main timeline, which only shows the thread root.
        Some(Relation::Thread(_)) => return None,
        _ => {}
    }
    if matches!(message.content.msgtype, MessageType::VerificationRequest(_))
        || unknown_msgtypes::hides(&message.content.msgtype)
    {
        return None;
    }

    let applied_edit = edits.iter().find_map(|edit| {
        check_validity_of_replacement_events(
            event.raw(),
            event.kind.encryption_info().map(AsRef::as_ref),
            edit.raw(),
            edit.kind.encryption_info().map(AsRef::as_ref),
        )
        .ok()?;
        let (_, msgtype) = replacement_of(edit)?;
        Some((edit, msgtype))
    });
    let hints = MediaPreviewHints::for_event(
        event.raw(),
        applied_edit.as_ref().map(|(edit, _)| edit.raw()),
    );
    let is_edited = applied_edit.is_some();
    let msgtype = applied_edit.map_or(message.content.msgtype, |(_, msgtype)| msgtype);
    Some(room_preview_from_msgtype(&msgtype, is_edited, &hints))
}

fn event_timestamp_millis(event: &TimelineEvent) -> i64 {
    event.timestamp().map(|t| t.get().into()).unwrap_or(0)
}

/// Falls back to the user id for a member without a display name, or one
/// not in the store.
async fn sender_name_and_avatar(room: &Room, user_id: &str) -> (String, Option<String>) {
    let member = match UserId::parse(user_id) {
        Ok(parsed_id) => room.get_member_no_sync(&parsed_id).await.ok().flatten(),
        Err(_) => None,
    };
    let name = member
        .as_ref()
        .and_then(|member| member.display_name())
        .unwrap_or(user_id)
        .to_owned();
    let avatar_url = member
        .as_ref()
        .and_then(|member| member.avatar_url())
        .map(ToString::to_string);
    (name, avatar_url)
}

#[cfg(test)]
mod tests {
    use super::{
        EventCacheScan, LatestPreview, ScanState, brief_from_visible_event, build_last_message,
        invite_brief, latest_visible_event, local_echo_brief, visible_event_from_sdk_latest,
    };
    use crate::client::testing::homeserver::{
        OWN_USER_ID, ROOM_ID, Requests, invited_client, routed_client_with_state, synced_client,
    };
    use crate::client::timeline::unknown_msgtypes::set_hidden_for_tests;
    use crate::dto::{MessagePreviewData, PreviewTextSpanData, PreviewThumbnailData};
    use matrix_sdk::{
        config::SyncSettings,
        deserialized_responses::TimelineEvent,
        latest_events::LatestEventValue,
        ruma::{
            push::{Action, Tweak},
            room_id,
            serde::Raw,
        },
    };
    use serde_json::{Value, json};

    const BLURHASH: &str = "LEHV6nWB2yk8pyo0adR*.7kCMdnj";

    fn event(event_type: &str, content: Value) -> TimelineEvent {
        event_by("@bob:localhost", "$event", event_type, content)
    }

    fn event_by(sender: &str, event_id: &str, event_type: &str, content: Value) -> TimelineEvent {
        let raw = Raw::new(&json!({
            "type": event_type,
            "event_id": event_id,
            "sender": sender,
            "origin_server_ts": 1,
            "content": content,
        }))
        .map(Raw::cast_unchecked)
        .unwrap_or_else(|_| unreachable!("static JSON serializes"));
        TimelineEvent::from_plaintext(raw)
    }

    fn text_edit(sender: &str, event_id: &str, body: &str) -> TimelineEvent {
        event_by(
            sender,
            event_id,
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": format!("* {body}"),
                "m.new_content": { "msgtype": "m.text", "body": body },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
            }),
        )
    }

    /// Scans `newest_first` like the event cache scan does and returns the
    /// preview of the first visible event.
    fn scanned_preview(newest_first: &[TimelineEvent]) -> Option<MessagePreviewData> {
        let mut scan_state = ScanState::default();
        newest_first.iter().find_map(|event| {
            match latest_visible_event(event, &mut scan_state)?.preview {
                LatestPreview::Message(preview) => Some(preview),
                LatestPreview::RoomEvent(_) => None,
            }
        })
    }

    fn text_preview(body: &str) -> Option<MessagePreviewData> {
        Some(MessagePreviewData::Text {
            body: body.to_owned(),
            spans: Vec::new(),
            is_emote: false,
        })
    }

    #[test]
    fn only_edits_by_the_original_sender_change_the_preview() {
        let original = event_by(
            "@bob:localhost",
            "$original",
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "hello" }),
        );
        let foreign_edit = text_edit("@mallory:localhost", "$foreign", "hacked");
        let own_edit = text_edit("@bob:localhost", "$own", "hello there");

        assert_eq!(
            scanned_preview(&[foreign_edit.clone(), original.clone()]),
            text_preview("hello")
        );
        assert_eq!(
            scanned_preview(&[foreign_edit, own_edit, original]),
            text_preview("hello there")
        );
    }

    #[test]
    fn only_polls_the_timeline_shows_are_previewed() {
        let answers = json!([
            { "id": "a", "org.matrix.msc1767.text": "Yes" },
            { "id": "b", "org.matrix.msc1767.text": "No" },
        ]);
        let unstable = event(
            "org.matrix.msc3381.poll.start",
            json!({
                "org.matrix.msc1767.text": "Lunch?",
                "org.matrix.msc3381.poll.start": {
                    "question": { "org.matrix.msc1767.text": "Lunch?" },
                    "answers": answers,
                },
            }),
        );
        let stable = event(
            "m.poll.start",
            json!({
                "m.text": [{ "body": "Lunch?" }],
                "m.poll": {
                    "question": { "m.text": [{ "body": "Lunch?" }] },
                    "answers": [
                        { "m.id": "a", "m.text": [{ "body": "Yes" }] },
                        { "m.id": "b", "m.text": [{ "body": "No" }] },
                    ],
                },
            }),
        );

        assert_eq!(
            preview(&unstable),
            Some(MessagePreviewData::Poll {
                question: "Lunch?".to_owned()
            })
        );
        assert_eq!(preview(&stable), None);
    }

    #[test]
    fn an_edited_image_shows_the_blurhash_of_its_replacement() {
        const EDITED_BLURHASH: &str = "00TI:j";
        let original = event_by(
            "@bob:localhost",
            "$original",
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "cat.png",
                "url": "mxc://localhost/cat",
                "info": { "xyz.amorgan.blurhash": BLURHASH },
            }),
        );
        let edit = event_by(
            "@bob:localhost",
            "$edit",
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "* cat.png",
                "url": "mxc://localhost/dog",
                "m.new_content": {
                    "msgtype": "m.image",
                    "body": "dog.png",
                    "url": "mxc://localhost/dog",
                    "info": { "blurhash": EDITED_BLURHASH },
                },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
            }),
        );

        let Some(MessagePreviewData::Image {
            thumbnail: Some(thumbnail),
            ..
        }) = scanned_preview(&[edit, original])
        else {
            panic!("expected an image preview with a thumbnail");
        };
        assert!(thumbnail.source.contains("mxc://localhost/dog"));
        assert_eq!(thumbnail.blurhash.as_deref(), Some(EDITED_BLURHASH));
    }

    fn preview(event: &TimelineEvent) -> Option<MessagePreviewData> {
        match latest_visible_event(event, &mut ScanState::default())?.preview {
            LatestPreview::Message(preview) => Some(preview),
            LatestPreview::RoomEvent(_) => None,
        }
    }

    fn text(body: &str) -> TimelineEvent {
        event(
            "m.room.message",
            json!({ "msgtype": "m.text", "body": body }),
        )
    }

    fn is_highlighted(event: &TimelineEvent) -> bool {
        latest_visible_event(event, &mut ScanState::default())
            .is_some_and(|visible| visible.is_highlighted)
    }

    #[test]
    fn only_events_whose_push_actions_highlight_are_mentions() {
        let mut mention = text("@tpl1 look");
        mention.set_push_actions(vec![
            Action::Notify,
            Action::SetTweak(Tweak::Highlight(true.into())),
        ]);
        let mut plain = text("just chatting");
        plain.set_push_actions(vec![Action::Notify]);
        let mut explicitly_not_highlighted = text("muted highlight");
        explicitly_not_highlighted.set_push_actions(vec![
            Action::Notify,
            Action::SetTweak(Tweak::Highlight(false.into())),
        ]);

        assert!(is_highlighted(&mention));
        assert!(!is_highlighted(&plain));
        assert!(!is_highlighted(&explicitly_not_highlighted));
        assert!(!is_highlighted(&text("no push actions computed")));
    }

    #[test]
    fn image_previews_carry_caption_and_thumbnail() {
        let image = event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "Sunset over the bay",
                "filename": "sunset.jpg",
                "url": "mxc://localhost/sunset",
                "info": {
                    "thumbnail_url": "mxc://localhost/sunset-thumb",
                    "blurhash": BLURHASH,
                },
            }),
        );
        assert_eq!(
            preview(&image),
            Some(MessagePreviewData::Image {
                caption: Some("Sunset over the bay".to_owned()),
                thumbnail: Some(PreviewThumbnailData {
                    source: r#"{"url":"mxc://localhost/sunset"}"#.to_owned(),
                    thumbnail_source: Some(r#"{"url":"mxc://localhost/sunset-thumb"}"#.to_owned()),
                    blurhash: Some(BLURHASH.to_owned()),
                    is_spoiler: false,
                }),
            })
        );
    }

    #[test]
    fn image_without_caption_has_none_and_spoilers_are_flagged() {
        let image = event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "cat.png",
                "url": "mxc://localhost/cat",
                "m.spoiler": {},
                "info": { "blurhash": BLURHASH },
            }),
        );
        assert_eq!(
            preview(&image),
            Some(MessagePreviewData::Image {
                caption: None,
                thumbnail: Some(PreviewThumbnailData {
                    source: r#"{"url":"mxc://localhost/cat"}"#.to_owned(),
                    thumbnail_source: None,
                    blurhash: Some(BLURHASH.to_owned()),
                    is_spoiler: true,
                }),
            })
        );
    }

    #[test]
    fn encrypted_thumbnails_are_kept() {
        let encrypted_file = |url: &str| {
            json!({
                "url": url,
                "key": {
                    "kty": "oct",
                    "key_ops": ["encrypt", "decrypt"],
                    "alg": "A256CTR",
                    "k": "qcHVMSgYg-71CauWBezXI5qkaRb0LuIy-Wx5kIaHMIA",
                    "ext": true,
                },
                "iv": "X85+XgHN+HEAAAAAAAAAAA",
                "hashes": { "sha256": "5qG4fFnbbVdlAB1Q72JDKwCagV6Dbkx9uds4rSak37c" },
                "v": "v2",
            })
        };
        let image = event(
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "secret.png",
                "file": encrypted_file("mxc://localhost/secret"),
                "info": { "thumbnail_file": encrypted_file("mxc://localhost/secret-thumb") },
            }),
        );
        let Some(MessagePreviewData::Image {
            thumbnail: Some(thumbnail),
            ..
        }) = preview(&image)
        else {
            panic!("expected an image preview with a thumbnail");
        };
        assert!(thumbnail.source.contains("mxc://localhost/secret"));
        assert!(
            thumbnail
                .thumbnail_source
                .is_some_and(|source| source.contains("mxc://localhost/secret-thumb"))
        );
    }

    #[test]
    fn videos_only_use_their_own_thumbnail() {
        let with_thumbnail = event(
            "m.room.message",
            json!({
                "msgtype": "m.video",
                "body": "clip.mp4",
                "url": "mxc://localhost/clip",
                "info": { "thumbnail_url": "mxc://localhost/clip-thumb" },
            }),
        );
        assert_eq!(
            preview(&with_thumbnail),
            Some(MessagePreviewData::Video {
                caption: None,
                thumbnail: Some(PreviewThumbnailData {
                    source: r#"{"url":"mxc://localhost/clip-thumb"}"#.to_owned(),
                    thumbnail_source: None,
                    blurhash: None,
                    is_spoiler: false,
                }),
            })
        );
        let without_thumbnail = event(
            "m.room.message",
            json!({
                "msgtype": "m.video",
                "body": "Look at this",
                "filename": "clip.mp4",
                "url": "mxc://localhost/clip",
            }),
        );
        assert_eq!(
            preview(&without_thumbnail),
            Some(MessagePreviewData::Video {
                caption: Some("Look at this".to_owned()),
                thumbnail: None,
            })
        );
    }

    #[test]
    fn stickers_carry_their_description_and_image() {
        let sticker = event(
            "m.sticker",
            json!({
                "body": "😺",
                "url": "mxc://localhost/cat-sticker",
                "info": {},
            }),
        );
        assert_eq!(
            preview(&sticker),
            Some(MessagePreviewData::Sticker {
                body: Some("😺".to_owned()),
                thumbnail: Some(PreviewThumbnailData {
                    source: r#"{"url":"mxc://localhost/cat-sticker"}"#.to_owned(),
                    thumbnail_source: None,
                    blurhash: None,
                    is_spoiler: false,
                }),
            })
        );
    }

    #[test]
    fn text_with_custom_emoticons_has_spans() {
        let text = event(
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "Party :party:",
                "format": "org.matrix.custom.html",
                "formatted_body": "Party <img data-mx-emoticon src=\"mxc://localhost/party\" alt=\":party:\" title=\":party:\" height=\"32\" />",
            }),
        );
        assert_eq!(
            preview(&text),
            Some(MessagePreviewData::Text {
                body: "Party :party:".to_owned(),
                spans: vec![
                    PreviewTextSpanData::Text {
                        text: "Party ".to_owned()
                    },
                    PreviewTextSpanData::Emoticon {
                        url: "mxc://localhost/party".to_owned(),
                        shortcode: ":party:".to_owned(),
                    },
                ],
                is_emote: false,
            })
        );
    }

    #[test]
    fn plain_text_has_no_spans() {
        let text = event(
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "hello\n  world" }),
        );
        assert_eq!(
            preview(&text),
            Some(MessagePreviewData::Text {
                body: "hello world".to_owned(),
                spans: Vec::new(),
                is_emote: false,
            })
        );
    }

    #[test]
    fn the_latest_event_keeps_its_event_id() {
        let visible = latest_visible_event(&text("hello"), &mut ScanState::default());
        assert_eq!(
            visible.and_then(|visible| visible.event_id).as_deref(),
            Some("$event")
        );
    }

    #[test]
    fn an_edit_without_its_original_is_flagged_as_a_replacement() {
        let edit = event(
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "* fixed",
                "m.new_content": { "msgtype": "m.text", "body": "fixed" },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
            }),
        );
        let Some(visible) = visible_event_from_sdk_latest(&edit) else {
            panic!("the edit is not shown as its original");
        };
        assert_eq!(visible.event_id.as_deref(), Some("$original"));
        assert!(visible.is_replacement);
        assert!(
            !latest_visible_event(&text("hello"), &mut ScanState::default())
                .is_some_and(|visible| visible.is_replacement)
        );
    }

    /// An edit to `**edit**`, sent like Element and Meteor do: `body` keeps
    /// the Markdown source. `media` goes into both contents.
    fn markdown_edit(msgtype: &str, media: Value) -> TimelineEvent {
        let mut content = json!({
            "msgtype": msgtype,
            "body": "* **edit**",
            "format": "org.matrix.custom.html",
            "formatted_body": "* <strong>edit</strong>",
            "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
        });
        let mut new_content = json!({
            "msgtype": msgtype,
            "body": "**edit**",
            "format": "org.matrix.custom.html",
            "formatted_body": "<strong>edit</strong>",
        });
        for content in [&mut content, &mut new_content] {
            if let (Some(content), Some(media)) = (content.as_object_mut(), media.as_object()) {
                content.extend(media.clone());
            }
        }
        content["m.new_content"] = new_content;
        event_by("@bob:localhost", "$edit", "m.room.message", content)
    }

    #[test]
    fn edits_preview_the_text_of_their_html_not_the_markdown_source() {
        for msgtype in ["m.text", "m.notice", "m.emote"] {
            let original = event_by(
                "@bob:localhost",
                "$original",
                "m.room.message",
                json!({ "msgtype": msgtype, "body": "hello" }),
            );
            let edit = markdown_edit(msgtype, json!({}));
            // Edits keep the msgtype, so an edited emote still reads as one.
            let expected = MessagePreviewData::Text {
                body: "edit".to_owned(),
                spans: Vec::new(),
                is_emote: msgtype == "m.emote",
            };

            assert_eq!(
                scanned_preview(&[edit.clone(), original]),
                Some(expected.clone()),
                "{msgtype}"
            );
            let sdk_latest = visible_event_from_sdk_latest(&edit).map(|visible| visible.preview);
            assert!(
                matches!(
                    sdk_latest,
                    Some(LatestPreview::Message(preview)) if preview == expected
                ),
                "{msgtype}"
            );
        }
    }

    #[test]
    fn formatted_messages_preview_the_text_of_their_html() {
        let markdown = event(
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "**bold** and `code`",
                "format": "org.matrix.custom.html",
                "formatted_body": "<strong>bold</strong> and <code>code</code>",
            }),
        );
        assert_eq!(preview(&markdown), text_preview("bold and code"));

        let reply_with_fallback = event(
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "> <@alice:localhost> quoted\n\n_answer_",
                "format": "org.matrix.custom.html",
                "formatted_body": "<mx-reply><blockquote>quoted</blockquote></mx-reply><em>answer</em>",
            }),
        );
        assert_eq!(preview(&reply_with_fallback), text_preview("answer"));
    }

    #[test]
    fn emotes_preview_as_emotes() {
        let emote = event(
            "m.room.message",
            json!({ "msgtype": "m.emote", "body": "waves" }),
        );
        assert_eq!(
            preview(&emote),
            Some(MessagePreviewData::Text {
                body: "waves".to_owned(),
                spans: Vec::new(),
                is_emote: true,
            })
        );
    }

    #[test]
    fn unknown_msgtypes_preview_the_text_of_their_html() {
        let weather = event(
            "m.room.message",
            json!({
                "msgtype": "org.example.weather",
                "body": "**Sunny**",
                "format": "org.matrix.custom.html",
                "formatted_body": "<strong>Sunny</strong>",
            }),
        );
        assert_eq!(preview(&weather), text_preview("Sunny"));
    }

    #[test]
    fn hidden_unknown_msgtypes_leave_the_preview_to_the_message_before() {
        let before = event_by(
            "@bob:localhost",
            "$before",
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "before" }),
        );
        let weather = event_by(
            "@bob:localhost",
            "$weather",
            "m.room.message",
            json!({ "msgtype": "org.example.weather", "body": "Sunny" }),
        );
        let newest_first = [weather, before];

        let shown = scanned_preview(&newest_first);
        set_hidden_for_tests(true);
        let hidden = scanned_preview(&newest_first);
        set_hidden_for_tests(false);

        assert_eq!(shown, text_preview("Sunny"));
        assert_eq!(hidden, text_preview("before"));
    }

    #[test]
    fn edited_captions_preview_the_text_of_their_html() {
        let original = event_by(
            "@bob:localhost",
            "$original",
            "m.room.message",
            json!({
                "msgtype": "m.image",
                "body": "cat",
                "filename": "cat.png",
                "url": "mxc://localhost/cat",
            }),
        );
        let edit = markdown_edit(
            "m.image",
            json!({ "filename": "cat.png", "url": "mxc://localhost/cat" }),
        );

        let Some(MessagePreviewData::Image { caption, .. }) = scanned_preview(&[edit, original])
        else {
            panic!("expected an image preview");
        };
        assert_eq!(caption.as_deref(), Some("edit"));
    }

    #[test]
    fn an_invite_from_an_unknown_inviter_names_no_sender() {
        let brief = invite_brief(None, 5);
        assert_eq!(brief.sender_id, "");
        assert_eq!(brief.sender_name, "");
        assert!(brief.is_system);
    }

    #[tokio::test]
    async fn an_invite_is_dated_by_its_member_event_rather_than_by_its_sync() {
        const ROOM: &str = "!invite:localhost";
        let client = invited_client(
            ROOM,
            vec![
                json!({
                    "type": "m.room.name",
                    "state_key": "",
                    "sender": "@bob:localhost",
                    "content": { "name": "Invite" },
                }),
                json!({
                    "type": "m.room.member",
                    "state_key": OWN_USER_ID,
                    "sender": "@bob:localhost",
                    "event_id": "$invite",
                    "origin_server_ts": 1_700_000_000_000_u64,
                    "content": { "membership": "invite" },
                }),
            ],
        )
        .await;
        let Some(room) = client.get_room(room_id!("!invite:localhost")) else {
            panic!("the invited room is missing");
        };
        let mut latest = match client
            .latest_events()
            .await
            .listen_and_subscribe_to_room(room.room_id())
            .await
        {
            Ok(Some(latest)) => latest,
            other => panic!("subscribing to the latest event failed: {other:?}"),
        };
        // The SDK only computes the latest event of a listened room on its
        // next update.
        if let Err(error) = client.sync_once(SyncSettings::new()).await {
            panic!("syncing failed: {error:?}");
        }
        while !matches!(latest.get().await, LatestEventValue::RemoteInvite { .. }) {
            latest.next().await;
        }

        let Some(brief) = build_last_message(&room, ROOM).await else {
            panic!("expected an invite preview");
        };
        assert_eq!(brief.preview, MessagePreviewData::Invitation);
        assert_eq!(brief.timestamp_millis, 1_700_000_000_000);
        assert_eq!(brief.sender_id, "@bob:localhost");
    }

    #[tokio::test]
    async fn the_sender_is_known_without_asking_the_server_for_members() {
        const ROOM: &str = "!names:localhost";
        let state = vec![json!({
            "type": "m.room.member",
            "state_key": "@bob:localhost",
            "sender": "@bob:localhost",
            "event_id": "$bob-name",
            "origin_server_ts": 3,
            "content": {
                "membership": "join",
                "displayname": "Bob",
                "avatar_url": "mxc://localhost/bob",
            },
        })];
        let requests = Requests::default();
        let client = routed_client_with_state(ROOM, state, requests.clone(), |_| None).await;
        let Some(room) = client.get_room(room_id!("!names:localhost")) else {
            panic!("the synced room is missing");
        };
        let Some(visible) = latest_visible_event(&text("hello"), &mut ScanState::default()) else {
            panic!("a text message is visible");
        };

        let brief = brief_from_visible_event(visible, &room).await;

        assert_eq!(brief.sender_name, "Bob");
        assert_eq!(
            brief.sender_avatar_url.as_deref(),
            Some("mxc://localhost/bob")
        );
        let member_requests = requests
            .beyond_sync()
            .into_iter()
            .filter(|line| line.contains("/members"))
            .collect::<Vec<_>>();
        assert!(member_requests.is_empty(), "{member_requests:?}");
    }

    #[tokio::test]
    async fn a_local_echo_is_sent_under_the_own_display_name() {
        const ROOM: &str = "!echo:localhost";
        let state = vec![json!({
            "type": "m.room.member",
            "state_key": OWN_USER_ID,
            "sender": OWN_USER_ID,
            "event_id": "$own-name",
            "origin_server_ts": 3,
            "content": { "membership": "join", "displayname": "Mina" },
        })];
        let client = routed_client_with_state(ROOM, state, Requests::default(), |_| None).await;
        let Some(room) = client.get_room(room_id!("!echo:localhost")) else {
            panic!("the synced room is missing");
        };

        let brief = local_echo_brief(&room).await;

        assert_eq!(brief.sender_name, "Mina");
        assert!(brief.is_own_message);
    }

    fn scanned(newest_first: &[TimelineEvent]) -> EventCacheScan {
        let mut scan_state = ScanState::default();
        let visible = newest_first
            .iter()
            .find_map(|event| latest_visible_event(event, &mut scan_state));
        EventCacheScan {
            unresolved_edit: visible
                .is_none()
                .then(|| scan_state.newest_unresolved_edit())
                .flatten(),
            visible,
            redacted_event_ids: scan_state.redacted_event_ids,
        }
    }

    #[test]
    fn an_edit_without_its_original_stands_in_without_its_content() {
        let scan = scanned(&[text_edit("@mallory:localhost", "$foreign", "hacked")]);
        assert!(scan.visible.is_none());
        let Some(placeholder) = scan.unresolved_edit else {
            panic!("the edit should stand in for the room's last message");
        };
        assert!(matches!(
            placeholder.preview,
            LatestPreview::Message(MessagePreviewData::Message)
        ));
        assert_eq!(placeholder.event_id.as_deref(), Some("$original"));
        assert_eq!(placeholder.sender_id, "@mallory:localhost");
        assert!(placeholder.is_replacement);
    }

    #[test]
    fn an_edit_without_its_original_leaves_an_older_message_shown() {
        let older = event_by(
            "@bob:localhost",
            "$older",
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "older" }),
        );
        let scan = scanned(&[text_edit("@mallory:localhost", "$foreign", "hacked"), older]);
        assert!(scan.unresolved_edit.is_none());
        assert_eq!(
            scan.visible.and_then(|visible| visible.event_id).as_deref(),
            Some("$older")
        );
    }

    #[test]
    fn edits_of_a_hidden_or_deleted_original_do_not_stand_in() {
        let thread_reply = event_by(
            "@bob:localhost",
            "$original",
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "in a thread",
                "m.relates_to": { "rel_type": "m.thread", "event_id": "$root" },
            }),
        );
        let edit = text_edit("@bob:localhost", "$edit", "still in a thread");
        let scan = scanned(&[edit.clone(), thread_reply]);
        assert!(scan.visible.is_none() && scan.unresolved_edit.is_none());

        let redaction = event_by(
            "@bob:localhost",
            "$redaction",
            "m.room.redaction",
            json!({ "redacts": "$original" }),
        );
        let scan = scanned(&[redaction, edit]);
        assert!(scan.visible.is_none() && scan.unresolved_edit.is_none());
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_room_whose_only_cached_event_is_an_unverifiable_edit_is_not_blank() {
        let edit = json!({
            "type": "m.room.message",
            "sender": "@mallory:localhost",
            "event_id": "$foreign",
            "origin_server_ts": 20,
            "content": {
                "msgtype": "m.text",
                "body": "* hacked",
                "m.new_content": { "msgtype": "m.text", "body": "hacked" },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$original" },
            },
        });
        let client = synced_client(vec![edit], || json!({ "chunk": [], "start": "p0" })).await;
        let Some(room) = client.get_room(room_id!("!room:localhost")) else {
            panic!("the synced room is missing");
        };

        let Some(brief) = build_last_message(&room, ROOM_ID).await else {
            panic!("the room should have a last message");
        };

        assert_eq!(brief.preview, MessagePreviewData::Message);
        assert_eq!(brief.sender_id, "@mallory:localhost");
        assert_eq!(brief.timestamp_millis, 20);
        assert!(brief.is_replacement);
    }
}
