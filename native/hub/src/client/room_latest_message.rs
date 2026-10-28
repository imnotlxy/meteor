//! Derives the room list preview (latest message) for a room.
//!
//! The preview text and its timestamp double as the room list sort key, so they
//! must match what the chat room timeline shows as its last message. Otherwise
//! opening a room swaps the preview and reorders the list. When a timeline is
//! open its last visible message is used directly; otherwise the room event
//! cache is scanned with the same visibility rules as the timeline projection,
//! and the SDK `latest_event` is only a fallback for rooms without cached events.

use super::spoilers::spoiler_safe_body;
use super::timeline::cached_last_message;
use super::timeline_projection::{pinned_events_change_text, poll_question_from_event_json};
use crate::dto::{ChatMessageData, RoomMessageBriefData};
use matrix_sdk::{
    Room,
    deserialized_responses::TimelineEvent,
    latest_events::LatestEventValue,
    ruma::{
        OwnedEventId, UserId,
        events::{
            AnySyncMessageLikeEvent, AnySyncStateEvent, AnySyncTimelineEvent,
            StateEventContentChange, SyncMessageLikeEvent, SyncStateEvent,
            room::{
                member::{MembershipChange, OriginalSyncRoomMemberEvent},
                message::{MessageType, OriginalSyncRoomMessageEvent, Relation},
                redaction::SyncRoomRedactionEvent,
            },
        },
    },
};
use matrix_sdk_ui::timeline::RoomPinnedEventsChange;
use std::collections::{HashMap, HashSet};

const STICKER_PREVIEW: &str = "Sticker";

struct LatestVisibleEvent {
    content: String,
    sender_id: String,
    timestamp_millis: i64,
    is_system: bool,
    /// Its text names the sender, whose display name is only resolved later.
    pinned_events_change: Option<RoomPinnedEventsChange>,
}

/// Reverse-scan state mirroring how the timeline folds edits and redactions
/// into their targets: scanning newest-first, an edit or redaction is met
/// before the event it applies to.
#[derive(Default)]
struct ScanState {
    latest_edit_for_event: HashMap<OwnedEventId, MessageType>,
    redacted_event_ids: HashSet<OwnedEventId>,
}

pub(super) async fn build_last_message(room: &Room, room_id: &str) -> Option<RoomMessageBriefData> {
    if let Some(message) = build_last_message_from_timeline_cache(room_id).await {
        return Some(message);
    }

    let latest = room.latest_event();
    if let LatestEventValue::LocalIsSending(_)
    | LatestEventValue::LocalHasBeenSent { .. }
    | LatestEventValue::LocalCannotBeSent(_) = latest
    {
        return Some(local_echo_brief(room));
    }

    if let Some(message) = build_last_message_from_event_cache(room).await {
        return Some(message);
    }

    match latest {
        LatestEventValue::Remote(event) => {
            let visible = visible_event_from_sdk_latest(&event)?;
            Some(brief_from_visible_event(visible, room).await)
        }
        LatestEventValue::RemoteInvite {
            inviter, timestamp, ..
        } => {
            let sender_id = inviter
                .map(|user_id| user_id.to_string())
                .unwrap_or_else(|| "System".to_string());
            Some(RoomMessageBriefData {
                content: "Invited you to this room".to_string(),
                timestamp_millis: timestamp.get().into(),
                sender_id: sender_id.clone(),
                sender_name: sender_id,
                is_own_message: false,
                is_system: true,
            })
        }
        LatestEventValue::None
        | LatestEventValue::LocalIsSending(_)
        | LatestEventValue::LocalHasBeenSent { .. }
        | LatestEventValue::LocalCannotBeSent(_) => None,
    }
}

fn local_echo_brief(room: &Room) -> RoomMessageBriefData {
    let timestamp_millis = room
        .latest_event_timestamp()
        .map(|t| t.get().into())
        .unwrap_or(0);
    RoomMessageBriefData {
        content: "Sending...".to_string(),
        timestamp_millis,
        sender_id: room.own_user_id().to_string(),
        sender_name: "You".to_string(),
        is_own_message: true,
        is_system: false,
    }
}

async fn build_last_message_from_timeline_cache(room_id: &str) -> Option<RoomMessageBriefData> {
    let latest_message = cached_last_message(room_id).await?;
    Some(RoomMessageBriefData {
        content: room_preview_from_chat_message(&latest_message),
        timestamp_millis: latest_message.timestamp_millis,
        sender_id: latest_message.sender_id.clone(),
        sender_name: latest_message.sender_name.clone(),
        is_own_message: latest_message.is_me,
        is_system: latest_message.is_system,
    })
}

async fn build_last_message_from_event_cache(room: &Room) -> Option<RoomMessageBriefData> {
    let (event_cache, _drop_handles) = room.event_cache().await.ok()?;
    let mut scan_state = ScanState::default();
    let latest = event_cache
        .rfind_map_event_in_memory_by(|event| latest_visible_event(event, &mut scan_state))
        .await
        .ok()??;

    Some(brief_from_visible_event(latest, room).await)
}

/// The SDK may hand back the edit event itself as the latest event; the
/// timeline would instead show the edited original, so fold the edit in here.
fn visible_event_from_sdk_latest(event: &TimelineEvent) -> Option<LatestVisibleEvent> {
    let mut scan_state = ScanState::default();
    if let Some(visible) = latest_visible_event(event, &mut scan_state) {
        return Some(visible);
    }
    let (_, edited_msgtype) = scan_state.latest_edit_for_event.into_iter().next()?;
    Some(LatestVisibleEvent {
        content: room_preview_from_msgtype(&edited_msgtype, true),
        sender_id: event.sender()?.to_string(),
        timestamp_millis: event_timestamp_millis(event),
        is_system: false,
        pinned_events_change: None,
    })
}

async fn brief_from_visible_event(event: LatestVisibleEvent, room: &Room) -> RoomMessageBriefData {
    let sender_name = get_sender_display_name(room, &event.sender_id)
        .await
        .unwrap_or_else(|| event.sender_id.clone());
    let content = match &event.pinned_events_change {
        Some(change) => pinned_events_change_text(&sender_name, change),
        None => event.content,
    };
    RoomMessageBriefData {
        content,
        timestamp_millis: event.timestamp_millis,
        is_own_message: event.sender_id == room.own_user_id().as_str(),
        sender_id: event.sender_id,
        sender_name,
        is_system: event.is_system,
    }
}

/// Mirrors `timeline_item_is_visible_message` / `timeline_item_to_chat_message`
/// for raw cached events so the room list agrees with the open timeline.
fn latest_visible_event(
    event: &TimelineEvent,
    scan_state: &mut ScanState,
) -> Option<LatestVisibleEvent> {
    let sender_id = event.sender()?.to_string();
    let timestamp_millis = event_timestamp_millis(event);

    if event.kind.is_utd() {
        return Some(LatestVisibleEvent {
            content: "Unable to decrypt message".to_string(),
            sender_id,
            timestamp_millis,
            is_system: false,
            pinned_events_change: None,
        });
    }

    let mut pinned_events_change = None;
    let (content, is_system) = match event.raw().deserialize().ok()? {
        AnySyncTimelineEvent::MessageLike(message_like) => (
            visible_message_like_content(event, message_like, scan_state)?,
            false,
        ),
        AnySyncTimelineEvent::State(AnySyncStateEvent::RoomMember(SyncStateEvent::Original(
            member,
        ))) => (member_event_content(&member)?, true),
        AnySyncTimelineEvent::State(AnySyncStateEvent::RoomPinnedEvents(pinned)) => {
            pinned_events_change = Some(match pinned {
                SyncStateEvent::Original(pinned) => {
                    RoomPinnedEventsChange::from(&StateEventContentChange::Original {
                        content: pinned.content,
                        prev_content: pinned.unsigned.prev_content,
                    })
                }
                SyncStateEvent::Redacted(_) => RoomPinnedEventsChange::Changed,
            });
            (String::new(), true)
        }
        AnySyncTimelineEvent::State(_) => return None,
    };

    Some(LatestVisibleEvent {
        content,
        sender_id,
        timestamp_millis,
        is_system,
        pinned_events_change,
    })
}

fn visible_message_like_content(
    event: &TimelineEvent,
    message_like: AnySyncMessageLikeEvent,
    scan_state: &mut ScanState,
) -> Option<String> {
    match message_like {
        AnySyncMessageLikeEvent::RoomMessage(SyncMessageLikeEvent::Original(message)) => {
            visible_room_message_content(message, scan_state)
        }
        AnySyncMessageLikeEvent::Sticker(SyncMessageLikeEvent::Original(sticker)) => {
            (!scan_state.redacted_event_ids.contains(&sticker.event_id))
                .then(|| STICKER_PREVIEW.to_string())
        }
        AnySyncMessageLikeEvent::RoomRedaction(SyncRoomRedactionEvent::Original(redaction)) => {
            if let Some(redacts) = redaction.redacts.or(redaction.content.redacts) {
                scan_state.redacted_event_ids.insert(redacts);
            }
            None
        }
        _ => {
            let json = serde_json::from_str(event.raw().json().get()).ok()?;
            poll_question_from_event_json(&json)
        }
    }
}

fn visible_room_message_content(
    message: OriginalSyncRoomMessageEvent,
    scan_state: &mut ScanState,
) -> Option<String> {
    if scan_state.redacted_event_ids.contains(&message.event_id) {
        return None;
    }
    match message.content.relates_to {
        Some(Relation::Replacement(replacement)) => {
            scan_state
                .latest_edit_for_event
                .entry(replacement.event_id)
                .or_insert(replacement.new_content.msgtype);
            return None;
        }
        // Hidden from the main timeline, which only shows the thread root.
        Some(Relation::Thread(_)) => return None,
        _ => {}
    }
    if matches!(message.content.msgtype, MessageType::VerificationRequest(_)) {
        return None;
    }

    let edited_msgtype = scan_state.latest_edit_for_event.remove(&message.event_id);
    let is_edited = edited_msgtype.is_some();
    let msgtype = edited_msgtype.unwrap_or(message.content.msgtype);
    Some(room_preview_from_msgtype(&msgtype, is_edited))
}

pub(super) fn member_event_content(member: &OriginalSyncRoomMemberEvent) -> Option<String> {
    let member_name = member
        .content
        .displayname
        .clone()
        .or_else(|| {
            member
                .unsigned
                .prev_content
                .as_ref()
                .and_then(|previous| previous.displayname.clone())
        })
        .unwrap_or_else(|| member.state_key.to_string());
    let text = match member.membership_change() {
        MembershipChange::Joined => format!("{member_name} joined the room"),
        MembershipChange::Invited => format!("{member_name} was invited"),
        MembershipChange::Left => format!("{member_name} left the room"),
        MembershipChange::InvitationAccepted => format!("{member_name} accepted the invitation"),
        MembershipChange::InvitationRejected => format!("{member_name} declined the invitation"),
        MembershipChange::InvitationRevoked => format!("{member_name}'s invitation was revoked"),
        MembershipChange::Kicked => format!("{member_name} was kicked"),
        MembershipChange::Banned => format!("{member_name} was banned"),
        MembershipChange::Unbanned => format!("{member_name} was unbanned"),
        MembershipChange::KickedAndBanned => format!("{member_name} was kicked and banned"),
        MembershipChange::Knocked => format!("{member_name} requested to join the room"),
        MembershipChange::KnockAccepted => format!("{member_name}'s join request was accepted"),
        MembershipChange::KnockRetracted => format!("{member_name} withdrew the join request"),
        MembershipChange::KnockDenied => format!("{member_name}'s join request was denied"),
        MembershipChange::ProfileChanged {
            displayname_change, ..
        } => {
            let change = displayname_change?;
            let new_name = change.new?;
            let previous_name = change.old.unwrap_or(member.sender.as_str());
            format!("{previous_name} changed their display name to {new_name}")
        }
        _ => return None,
    };
    Some(text)
}

/// Mirrors `room_preview_from_chat_message` for a message that has not been
/// projected into a `ChatMessageData`.
pub(super) fn room_preview_from_msgtype(msgtype: &MessageType, is_edited: bool) -> String {
    let (body, formatted) = match msgtype {
        MessageType::Image(image) => (image.caption().unwrap_or(""), image.formatted_caption()),
        MessageType::Audio(audio) => (audio.caption().unwrap_or(""), audio.formatted_caption()),
        MessageType::File(file) => (file.caption().unwrap_or(""), file.formatted_caption()),
        MessageType::Text(text) => (text.body.as_str(), text.formatted.as_ref()),
        MessageType::Notice(notice) => (notice.body.as_str(), notice.formatted.as_ref()),
        MessageType::Emote(emote) => (emote.body.as_str(), emote.formatted.as_ref()),
        other => (other.body(), None),
    };
    let html = formatted
        .filter(|formatted| formatted.format.as_str() == "org.matrix.custom.html")
        .map(|formatted| formatted.body.as_str());
    let body = spoiler_safe_body(body, html);
    let body = body.trim();
    if !body.is_empty() {
        return collapse_whitespace(room_preview_body(body, is_edited));
    }
    match msgtype {
        MessageType::Image(_) => "Image".to_string(),
        MessageType::Audio(audio) => audio_preview_label(audio.voice.is_some()),
        MessageType::File(file) => format!("File: {}", file.filename()),
        _ => "New message".to_string(),
    }
}

fn room_preview_from_chat_message(message: &ChatMessageData) -> String {
    if message.is_sticker {
        return STICKER_PREVIEW.to_string();
    }
    let body = message.body.trim();
    if !body.is_empty() {
        return collapse_whitespace(room_preview_body(body, message.is_edited));
    }
    if message.image_source.is_some() {
        return "Image".to_string();
    }
    if message.audio_source.is_some() {
        return audio_preview_label(message.is_voice_message);
    }
    if let Some(file_name) = message.file_name.as_deref() {
        return format!("File: {file_name}");
    }
    if let Some(poll) = message.poll.as_ref() {
        return poll.question.clone();
    }

    "New message".to_string()
}

fn room_preview_body(body: &str, is_edited: bool) -> &str {
    if is_edited {
        return body.strip_prefix("* ").unwrap_or(body);
    }

    body
}

fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn audio_preview_label(is_voice_message: bool) -> String {
    if is_voice_message {
        "Voice message".to_string()
    } else {
        "Audio".to_string()
    }
}

fn event_timestamp_millis(event: &TimelineEvent) -> i64 {
    event.timestamp().map(|t| t.get().into()).unwrap_or(0)
}

async fn get_sender_display_name(room: &Room, user_id: &str) -> Option<String> {
    let parsed_id = UserId::parse(user_id).ok()?;
    room.get_member(&parsed_id)
        .await
        .ok()
        .flatten()
        .and_then(|m| m.display_name().map(|d| d.to_owned()))
}
