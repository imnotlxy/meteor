//! L3: items worded for Dart. Everything here is a function of the item and
//! the room as it is now, so re-projecting an item is always safe and only
//! ever needed for what a [`crate::item::DirtySet`] names.

use crate::{
    calls::CallOutcome,
    item::{CallItem, ItemContent, ItemId, ItemModel, LocalSendState, ReactionGroup},
};
use meteor_dto::{
    CallIntentData, ChatAudioData, ChatCallData, ChatCallOutcomeData, ChatCallParticipantData,
    ChatFailedChangeData, ChatFileData, ChatImageData, ChatMessageData, ChatMessageReactionData,
    ChatMessageReactionSenderData, ChatMessageSendState, ChatPollAnswerData, ChatPollData,
    ChatPollVoterData, ChatReadReceiptData, ChatReplyDetailsData, ChatSpoilerData,
    ChatThreadSummaryData, ChatVideoData, LinkPreviewData, MessageContent, MessageContentKind,
    MessagePreviewData, RoomMediaHistoryItemData, RoomMediaKind, ThreadEventPreviewData,
    plain_chat_message,
};
use meteor_rules::reply_quote::without_plain_reply_quote;
use meteor_rules::{
    animation::media_animation_hints,
    blurhash::{media_blurhash, valid_blurhash},
    calls::CallIntent,
    content::{
        MediaPreviewHints, VisualMedia, custom_formatted_body, duration_millis_u32,
        media_source_json, message_type_is_forwardable, message_type_supports_edit,
        room_preview_from_msgtype, visual_media,
    },
    html::{is_plain_text_html, shown_body_and_document},
    link_previews::bundled_link_previews,
    names::name_without_profile,
    polls::ResolvedPoll,
    preview::Shown,
    redactions::{Redaction, chat_redaction},
    spoilers::{media_spoiler_from_event_json, spoiler_safe_body},
};
use ruma::{
    EventId, OwnedUserId, UserId,
    events::{
        AnySyncMessageLikeEvent, AnySyncTimelineEvent, MessageLikeEventType, StateEventType,
        SyncMessageLikeEvent,
        poll::start::PollKind,
        room::{
            MediaSource,
            message::{
                AudioMessageEventContent, FileMessageEventContent, FormattedBody, MessageType,
                Relation,
            },
            power_levels::RoomPowerLevels,
        },
        sticker::StickerEventContent,
    },
    html::RemoveReplyFallback,
    serde::Raw,
};
use std::{
    collections::{BTreeSet, HashSet},
    sync::Arc,
};

/// What the user may do with messages of the room.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RoomMessagePermissions {
    pub can_redact_own: bool,
    pub can_redact_others: bool,
    pub can_send_room_message: bool,
    pub can_pin: bool,
    pub can_react: bool,
}

impl RoomMessagePermissions {
    pub fn from_power_levels(power_levels: &RoomPowerLevels, own_user_id: &UserId) -> Self {
        Self {
            can_redact_own: power_levels.user_can_redact_own_event(own_user_id),
            can_redact_others: power_levels.user_can_redact_event_of_other(own_user_id),
            can_send_room_message: power_levels
                .user_can_send_message(own_user_id, MessageLikeEventType::RoomMessage),
            can_pin: power_levels
                .user_can_send_state(own_user_id, StateEventType::RoomPinnedEvents),
            can_react: power_levels
                .user_can_send_message(own_user_id, MessageLikeEventType::Reaction),
        }
    }

    /// While the power levels are unknown, the user is taken for a plain
    /// member.
    pub fn of_plain_member() -> Self {
        Self {
            can_redact_own: true,
            can_redact_others: false,
            can_send_room_message: true,
            can_pin: false,
            can_react: true,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Profile {
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
}

/// Room members as far as they are known. A member not known yet shows by
/// their id; projecting again once they are takes care of the rest.
pub trait Profiles {
    fn profile(&self, user_id: &UserId) -> Option<Profile>;
}

/// What a message shows of other events, which the caller keeps.
pub trait ItemDetails {
    fn reply_details(&self, event_id: &str) -> ChatReplyDetailsData;
    fn thread_summary(&self, event_id: &EventId) -> Option<ChatThreadSummaryData>;
    /// See [`crate::receipts::Receipts::placed`].
    fn read_receipts(&self, event_id: &EventId) -> Vec<ChatReadReceiptData>;
}

/// The room around the items being projected.
#[derive(Clone, Copy)]
pub struct ProjectionContext<'a> {
    pub own_user_id: &'a UserId,
    pub permissions: RoomMessagePermissions,
    pub pinned_event_ids: &'a HashSet<String>,
    pub send_queue_paused: bool,
    pub profiles: &'a dyn Profiles,
    pub details: &'a dyn ItemDetails,
}

/// The message `item` shows as.
pub fn project(item: &ItemModel, ctx: &ProjectionContext<'_>) -> ChatMessageData {
    let sender_id = item.sender.to_string();
    let (sender_name, sender_avatar_url) = sender_name_and_avatar(&item.sender, ctx.profiles);
    let event_id = item.event_id.as_ref().map(ToString::to_string);
    let is_own = item.sender == ctx.own_user_id;
    let mut data = ChatMessageData {
        id: item.display_id.clone(),
        sender_avatar_url,
        timestamp_millis: item.timestamp.get().into(),
        is_me: is_own,
        is_highlighted: item.is_highlighted,
        is_edited: item.is_edited,
        latest_edit_event_id: item
            .latest_edit
            .as_ref()
            .and_then(|edit| edit.get_field::<String>("event_id").ok().flatten()),
        transaction_id: match &item.id {
            ItemId::Event(_) => None,
            ItemId::Local(transaction_id) => Some(transaction_id.to_string()),
        },
        send_state: item
            .send_state
            .as_ref()
            .and_then(|state| chat_message_send_state(state, ctx.send_queue_paused)),
        send_failure: match &item.send_state {
            Some(LocalSendState::Failed(failure)) => failure.clone(),
            _ => None,
        },
        failed_change: item
            .failed_change
            .as_ref()
            .map(|change| ChatFailedChangeData {
                transaction_id: change.transaction_id.to_string(),
                failure: change.failure.clone(),
            }),
        reactions: item
            .reactions
            .iter()
            .map(|group| chat_reaction(group, ctx.own_user_id))
            .collect(),
        content_kind: None,
        can_pin: false,
        ..plain_chat_message(event_id, sender_id, sender_name, String::new())
    };
    fill_content(&mut data, item, ctx);
    fill_permissions(&mut data, item, ctx);
    if let Some(event_id) = &item.event_id {
        data.read_receipts = ctx.details.read_receipts(event_id);
        data.thread_summary = ctx.details.thread_summary(event_id);
    }
    data.reply_details = item
        .reply_to
        .as_deref()
        .map(|event_id| ctx.details.reply_details(event_id));
    data.reply_to_event_id = item.reply_to.clone();
    data
}

fn fill_content(data: &mut ChatMessageData, item: &ItemModel, ctx: &ProjectionContext<'_>) {
    let mut media = MediaPreviewHints::default();
    match &item.content {
        ItemContent::Message(msgtype) => media = fill_message(data, item, msgtype),
        ItemContent::Sticker(sticker) => {
            data.body = sticker.body.clone();
            data.content = sticker_content(sticker);
        }
        ItemContent::Poll(poll) => {
            data.body = poll.content.question.clone();
            data.content = MessageContent::Poll {
                poll: chat_poll_data(poll, ctx.own_user_id),
            };
        }
        ItemContent::UnableToDecrypt => data.content = MessageContent::UnableToDecrypt,
        ItemContent::Redacted(redaction) => {
            data.content = MessageContent::Redacted {
                redaction: redaction_data(redaction.as_ref(), ctx),
            };
        }
        ItemContent::Call(call) => {
            data.content = MessageContent::Call {
                call: chat_call_data(call, ctx),
            };
        }
        ItemContent::RoomEvent(draft) => {
            let event = draft.clone().into_data(
                &data.sender_id,
                data.sender_name.clone(),
                ctx.own_user_id.as_str(),
            );
            data.preview = MessagePreviewData::RoomEvent {
                event: event.clone(),
            };
            data.content = MessageContent::RoomEvent { event };
        }
    }
    if let Some(shown) = shown(item, media) {
        data.preview = shown.preview();
    }
}

/// What `item` shows, for [`Shown::preview`] to word, `media` being what
/// filling in a message found of its media. `None` for a room event, whose
/// wording takes who sent it.
fn shown(item: &ItemModel, media: MediaPreviewHints) -> Option<Shown<'_>> {
    Some(match &item.content {
        ItemContent::Message(msgtype) => Shown::Message {
            msgtype,
            is_edited: item.is_edited,
            hints: MediaPreviewHints {
                has_reply_fallback: keeps_reply_fallback(item, msgtype),
                ..media
            },
        },
        ItemContent::Sticker(sticker) => Shown::Sticker(sticker),
        ItemContent::Poll(poll) => Shown::Poll {
            question: poll.content.question.clone(),
        },
        ItemContent::UnableToDecrypt => Shown::UnableToDecrypt,
        ItemContent::Redacted(_) => Shown::Deleted,
        ItemContent::Call(call) => Shown::Call {
            is_video: call.session.intent == Some(CallIntent::Video),
        },
        ItemContent::RoomEvent(_) => return None,
    })
}

fn redaction_data(
    redaction: Option<&Redaction>,
    ctx: &ProjectionContext<'_>,
) -> meteor_dto::ChatRedactionData {
    let name = redaction
        .and_then(|redaction| ctx.profiles.profile(&redaction.redacted_by))
        .and_then(|profile| profile.display_name);
    chat_redaction(redaction, name, ctx.own_user_id)
}

/// Returns what the preview shows of the message's media.
fn fill_message(
    data: &mut ChatMessageData,
    item: &ItemModel,
    msgtype: &MessageType,
) -> MediaPreviewHints {
    fill_msgtype(data, msgtype, shows_a_reply(item));
    data.formatted_body = data
        .formatted_body
        .take()
        .filter(|html| !(item.is_edited && is_plain_text_html(html, &data.body)));
    // A custom message type is sanitized here and has its document already.
    data.document = match &data.formatted_body {
        Some(_) => data.document.take().or_else(|| item.document.clone()),
        None => None,
    };
    data.emote_document = data
        .formatted_body
        .as_ref()
        .and_then(|_| item.emote_document.clone());
    data.body = spoiler_safe_body(&data.body, data.formatted_body.as_deref());
    let events_newest_first = || item.latest_edit.iter().chain([&item.original]);
    let media = fill_media(
        &mut data.content,
        msgtype,
        &item.original,
        events_newest_first,
    );
    data.link_previews = bundled_previews(item);
    media
}

/// An edit's new content leaves out the quote a reply starts with.
fn shows_a_reply(item: &ItemModel) -> bool {
    item.reply_to.is_some() && !item.is_edited
}

/// Sanitizing only knows the message types ruma models.
fn keeps_reply_fallback(item: &ItemModel, msgtype: &MessageType) -> bool {
    shows_a_reply(item) && matches!(msgtype, MessageType::_Custom(_))
}

/// The spoiler belongs to the media, so it comes from the original event:
/// caption edits rebuild the content without it. Returns what the preview
/// shows of the media.
/// The previews the shown version of the message bundles: an edit's own
/// content replaces the original's, and the previews with it.
fn bundled_previews(item: &ItemModel) -> Option<Vec<LinkPreviewData>> {
    let content = |event: &Raw<AnySyncTimelineEvent>| {
        event
            .get_field::<serde_json::Value>("content")
            .ok()
            .flatten()
    };
    let shown = match &item.latest_edit {
        Some(edit) => content(edit)?.get("m.new_content")?.clone(),
        None => content(&item.original)?,
    };
    bundled_link_previews(&shown)
}

fn fill_media<'a, Events>(
    content: &mut MessageContent,
    msgtype: &MessageType,
    original: &Raw<AnySyncTimelineEvent>,
    events_newest_first: impl Fn() -> Events,
) -> MediaPreviewHints
where
    Events: Iterator<Item = &'a Raw<AnySyncTimelineEvent>>,
{
    let Some(media) = visual_media(msgtype) else {
        return MediaPreviewHints::default();
    };
    let media_spoiler =
        media_spoiler_from_event_json(original.json().get()).map(|spoiler| ChatSpoilerData {
            reason: spoiler.reason,
        });
    let blurhash = media_blurhash(events_newest_first(), media.info_blurhash);
    let hints = media_animation_hints(events_newest_first());
    let is_spoiler = media_spoiler.is_some();
    match content {
        MessageContent::Image { image, spoiler } => {
            image.blurhash = blurhash.clone();
            image.is_animated = hints.is_animated;
            *spoiler = media_spoiler;
        }
        MessageContent::Video { video, spoiler, .. } => {
            *video = video_data(&media, blurhash.clone(), hints.loops);
            *spoiler = media_spoiler;
        }
        _ => {}
    }
    MediaPreviewHints {
        is_spoiler,
        blurhash,
        ..MediaPreviewHints::default()
    }
}

fn fill_permissions(data: &mut ChatMessageData, item: &ItemModel, ctx: &ProjectionContext<'_>) {
    let is_sent = data.event_id.is_some();
    let is_content = !data.content.is_system();
    let may_redact = if data.is_me {
        ctx.permissions.can_redact_own
    } else {
        ctx.permissions.can_redact_others
    };
    data.can_delete = is_sent && is_content && may_redact;
    data.can_pin = is_sent && is_content && ctx.permissions.can_pin;
    data.can_react = is_sent && is_content && ctx.permissions.can_react;
    data.is_pinned = data
        .event_id
        .as_ref()
        .is_some_and(|event_id| ctx.pinned_event_ids.contains(event_id));
    // Changing the answers of a poll someone already voted in would turn
    // their vote into one for something else, so polls are only editable
    // until the first vote.
    let is_supported_edit_type = match (&item.content, data.content.poll()) {
        (_, Some(poll)) => !poll.is_closed && !poll.has_votes,
        (ItemContent::Message(msgtype), _) => message_type_supports_edit(msgtype),
        _ => false,
    };
    data.can_edit = is_sent
        && is_content
        && ctx.permissions.can_send_room_message
        && is_supported_edit_type
        && data.is_me;
    data.can_forward = is_sent
        && match &item.content {
            ItemContent::Message(msgtype) => message_type_is_forwardable(msgtype),
            ItemContent::Sticker(_) | ItemContent::Poll(_) => true,
            _ => false,
        };
}

/// The own reaction first, then the others in the order they were sent, so
/// Dart can show the first few names without reordering every sender.
fn chat_reaction(group: &ReactionGroup, own_user_id: &UserId) -> ChatMessageReactionData {
    let mut senders = group
        .senders
        .iter()
        .map(|sender| ChatMessageReactionSenderData {
            user_id: sender.user_id.to_string(),
            timestamp: sender.timestamp.get().into(),
            is_me: sender.user_id == own_user_id,
        })
        .collect::<Vec<_>>();
    senders.sort_by_key(|sender| !sender.is_me);
    ChatMessageReactionData {
        key: group.key.clone(),
        shortcode: group.shortcode.clone(),
        count: group.senders.len() as u32,
        is_me: senders.iter().any(|sender| sender.is_me),
        senders,
    }
}

fn message_content_kind(msgtype: &MessageType) -> Option<MessageContentKind> {
    match msgtype {
        MessageType::Text(_)
        | MessageType::Notice(_)
        | MessageType::Emote(_)
        | MessageType::_Custom(_) => Some(MessageContentKind::Text),
        MessageType::Image(_) => Some(MessageContentKind::Image),
        MessageType::Video(_) => Some(MessageContentKind::Video),
        MessageType::Audio(audio) if audio.voice.is_some() => Some(MessageContentKind::Voice),
        MessageType::File(_) | MessageType::Audio(_) => Some(MessageContentKind::File),
        _ => None,
    }
}

fn video_data(media: &VisualMedia<'_>, blurhash: Option<String>, loops: bool) -> ChatVideoData {
    ChatVideoData {
        thumbnail_source: media.thumbnail_source.and_then(media_source_json),
        blurhash,
        duration_millis: media.duration_millis,
        width: media.width,
        height: media.height,
        loops,
    }
}

/// A recoverable failure keeps the request queued and the room's send queue
/// resumes on its own, so only a wedged request is shown as failed.
fn chat_message_send_state(
    state: &LocalSendState,
    send_queue_paused: bool,
) -> Option<ChatMessageSendState> {
    match state {
        LocalSendState::Sent(_) => None,
        LocalSendState::Failed(_) => Some(ChatMessageSendState::Failed),
        LocalSendState::Queued if send_queue_paused => Some(ChatMessageSendState::Waiting),
        LocalSendState::Queued => Some(ChatMessageSendState::Sending),
    }
}

/// A member's name and avatar, or their localpart while they are unknown.
pub fn sender_name_and_avatar(
    user_id: &UserId,
    profiles: &dyn Profiles,
) -> (String, Option<String>) {
    let profile = profiles.profile(user_id).unwrap_or_default();
    (
        profile
            .display_name
            .unwrap_or_else(|| name_without_profile(user_id)),
        profile.avatar_url,
    )
}

/// `item` as a thread root, thread reply or replied-to message shows it.
pub fn thread_event_preview(item: &ItemModel, profiles: &dyn Profiles) -> ThreadEventPreviewData {
    let (sender_name, sender_avatar_url) = sender_name_and_avatar(&item.sender, profiles);
    ThreadEventPreviewData {
        event_id: item.event_id.as_ref().map(ToString::to_string),
        sender_id: item.sender.to_string(),
        sender_name,
        sender_avatar_url,
        preview: content_preview(item),
        timestamp_millis: item.timestamp.get().into(),
    }
}

/// Preview of an event shown outside the timeline, where a room event is
/// one more message: nothing there words it by its sender.
fn content_preview(item: &ItemModel) -> MessagePreviewData {
    shown(item, MediaPreviewHints::default())
        .map_or(MessagePreviewData::Message, |shown| shown.preview())
}

fn chat_call_data(call: &CallItem, ctx: &ProjectionContext<'_>) -> ChatCallData {
    let session = &call.session;
    let participant = |user_id: &OwnedUserId| {
        let (name, avatar_url) = sender_name_and_avatar(user_id, ctx.profiles);
        ChatCallParticipantData {
            user_id: user_id.to_string(),
            name,
            avatar_url,
            is_me: user_id == ctx.own_user_id,
        }
    };
    ChatCallData {
        intent: session.intent.map(|intent| match intent {
            CallIntent::Audio => CallIntentData::Audio,
            CallIntent::Video => CallIntentData::Video,
        }),
        outcome: match call.outcome {
            CallOutcome::Ended => ChatCallOutcomeData::Ended,
            CallOutcome::Missed => ChatCallOutcomeData::Missed,
            CallOutcome::DeclinedByUser => ChatCallOutcomeData::Declined,
            CallOutcome::DeclinedByOthers => ChatCallOutcomeData::DeclinedByOthers,
            CallOutcome::NoAnswer => ChatCallOutcomeData::NoAnswer,
        },
        is_outgoing: session.started_by == ctx.own_user_id,
        is_open: session.is_open,
        started_at_millis: session.started_at.get().into(),
        ended_at_millis: session.ended_at.map(|ended_at| ended_at.get().into()),
        participants: session.participants.iter().map(participant).collect(),
        decliners: session
            .decliners(ctx.own_user_id)
            .map(participant)
            .collect(),
    }
}

/// `total_votes` counts voters, not selections, so a multiple choice voter
/// counts once. MSC3381 treats a kind it does not know as undisclosed, so
/// only a disclosed poll shows its results while open; until then counts and
/// voters stay in the hub, and only `has_votes` and the user's own choice
/// leave it.
fn chat_poll_data(poll: &ResolvedPoll, own_user_id: &UserId) -> ChatPollData {
    let hide_results_until_closed = !matches!(poll.content.kind, PollKind::Disclosed);
    let results_visible = poll.is_closed || !hide_results_until_closed;
    let own_user_id = own_user_id.as_str();
    let answers = poll
        .content
        .answers
        .iter()
        .map(|answer| {
            let voters = poll
                .votes
                .get(&answer.id)
                .map(Vec::as_slice)
                .unwrap_or_default();
            ChatPollAnswerData {
                id: answer.id.clone(),
                text: answer.text.clone(),
                vote_count: results_visible.then_some(voters.len() as u32),
                is_selected: voters.iter().any(|user_id| user_id == own_user_id),
                voters: if results_visible {
                    poll_voters(voters, own_user_id)
                } else {
                    Vec::new()
                },
            }
        })
        .collect::<Vec<_>>();
    let voter_count = poll.votes.values().flatten().collect::<BTreeSet<_>>().len() as u32;

    ChatPollData {
        question: poll.content.question.clone(),
        answers,
        total_votes: results_visible.then_some(voter_count),
        has_votes: voter_count > 0,
        max_selections: u32::try_from(poll.content.max_selections).unwrap_or(1),
        hide_results_until_closed,
        results_visible,
        is_closed: poll.is_closed,
    }
}

fn poll_voters(voters: &[String], own_user_id: &str) -> Vec<ChatPollVoterData> {
    let mut voters = voters
        .iter()
        .map(|user_id| ChatPollVoterData {
            user_id: user_id.clone(),
            is_me: user_id == own_user_id,
        })
        .collect::<Vec<_>>();
    voters.sort_by_key(|voter| !voter.is_me);
    voters
}

/// Fills in the body and everything the message type alone says. Only the
/// caller knows about edits, so the media parts read from events are left to
/// [`fill_media`].
fn fill_msgtype(data: &mut ChatMessageData, msgtype: &MessageType, is_reply: bool) {
    data.content_kind = message_content_kind(msgtype);
    data.content = message_content(msgtype).unwrap_or(MessageContent::Text);
    let (body, formatted) = match msgtype {
        MessageType::Image(image) => (image.caption().unwrap_or(""), image.formatted_caption()),
        MessageType::Audio(audio) => (audio.caption().unwrap_or(""), audio.formatted_caption()),
        MessageType::File(file) => (file.caption().unwrap_or(""), file.formatted_caption()),
        MessageType::Video(video) => (video.caption().unwrap_or(""), video.formatted_caption()),
        MessageType::Text(text) => (text.body.as_str(), text.formatted.as_ref()),
        MessageType::Notice(notice) => (notice.body.as_str(), notice.formatted.as_ref()),
        MessageType::Emote(emote) => (emote.body.as_str(), emote.formatted.as_ref()),
        // Sanitizing only knows the message types ruma models, so a custom
        // one still carries its reply fallback and its HTML as sent.
        other => {
            let reply_fallback = if is_reply {
                RemoveReplyFallback::Yes
            } else {
                RemoveReplyFallback::No
            };
            let body = if is_reply {
                without_plain_reply_quote(other.body())
            } else {
                other.body()
            };
            let shown = match custom_formatted_body(other)
                .as_ref()
                .and_then(html_formatted_body)
            {
                Some(html) => shown_body_and_document(body, &html, reply_fallback),
                None => (body.to_owned(), None),
            };
            data.body = shown.0;
            (data.formatted_body, data.document) = match shown.1 {
                Some(shown) => (Some(shown.html), Some(Arc::new(shown.document))),
                None => (None, None),
            };
            return;
        }
    };
    data.body = body.to_owned();
    data.formatted_body = formatted.and_then(html_formatted_body);
}

/// A message the homeserver's `/search` found, as the search page lists it.
/// It is not part of any timeline, so it carries no reactions, receipts or
/// permissions; opening it loads it into a focused timeline. `None` for
/// anything but an original `m.room.message`, and for edits, whose original
/// is what the timeline shows.
pub fn search_result_to_chat_message(
    raw: &Raw<AnySyncTimelineEvent>,
    sender_name: String,
    sender_avatar_url: Option<String>,
    own_user_id: &UserId,
) -> Option<ChatMessageData> {
    let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(event),
    )) = crate::event::read_event(raw).ok()?
    else {
        return None;
    };
    let is_reply = match &event.content.relates_to {
        Some(Relation::Replacement(_)) => return None,
        Some(Relation::Reply { .. }) => true,
        // Falling back is what a thread client does to any message of a
        // thread, with no quote of what it points at.
        Some(Relation::Thread(thread)) => thread.in_reply_to.is_some() && !thread.is_falling_back,
        _ => false,
    };
    let msgtype = &event.content.msgtype;
    if matches!(msgtype, MessageType::VerificationRequest(_)) {
        return None;
    }
    let event_id = event.event_id.to_string();
    let mut data = ChatMessageData {
        id: event_id.clone(),
        is_me: event.sender == own_user_id,
        sender_avatar_url,
        timestamp_millis: event.origin_server_ts.get().into(),
        can_pin: false,
        ..plain_chat_message(
            Some(event_id),
            event.sender.to_string(),
            sender_name,
            String::new(),
        )
    };
    fill_msgtype(&mut data, msgtype, false);
    // Unlike the timeline, raw events still carry their reply fallback.
    if is_reply {
        data.body = without_plain_reply_quote(&data.body).to_owned();
    }
    data.body = spoiler_safe_body(&data.body, data.formatted_body.as_deref());
    // Search results show plain text only.
    data.formatted_body = None;
    data.document = None;
    data.emote_document = None;
    let media = fill_media(&mut data.content, msgtype, raw, || std::iter::once(raw));
    data.preview = room_preview_from_msgtype(
        msgtype,
        false,
        &MediaPreviewHints {
            has_reply_fallback: is_reply,
            ..media
        },
    );
    Some(data)
}

/// An image or video message read on its own, as the room media grid lists
/// it: like a search result, with what the event alone says of the media.
/// `None` for anything else, and for edits, whose original is what the grid
/// shows. Stickers are left out like in the image gallery: they are reactions
/// more than shared media.
pub fn room_media_history_item(
    raw: &Raw<AnySyncTimelineEvent>,
    own_user_id: &UserId,
) -> Option<RoomMediaHistoryItemData> {
    let AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
        SyncMessageLikeEvent::Original(event),
    )) = crate::event::read_event(raw).ok()?
    else {
        return None;
    };
    if matches!(event.content.relates_to, Some(Relation::Replacement(_))) {
        return None;
    }
    let msgtype = &event.content.msgtype;
    let mut content = message_content(msgtype)?;
    fill_media(&mut content, msgtype, raw, || std::iter::once(raw));
    let event_id = event.event_id.to_string();
    let is_me = event.sender == own_user_id;
    let timestamp_millis = event.origin_server_ts.get().into();
    match content {
        MessageContent::Image { image, spoiler } => Some(RoomMediaHistoryItemData {
            event_id,
            kind: RoomMediaKind::Image,
            source: image.source,
            thumbnail_source: image.thumbnail_source,
            blurhash: image.blurhash,
            width: image.width,
            height: image.height,
            duration_millis: None,
            file_name: image.file_name.unwrap_or_default(),
            mime_type: image.mime_type,
            size: image.size,
            is_spoiler: spoiler.is_some(),
            spoiler_reason: spoiler.and_then(|spoiler| spoiler.reason),
            is_me,
            timestamp_millis,
        }),
        MessageContent::Video {
            file,
            video,
            spoiler,
        } => Some(RoomMediaHistoryItemData {
            event_id,
            kind: RoomMediaKind::Video,
            source: file.source,
            thumbnail_source: video.thumbnail_source,
            blurhash: video.blurhash,
            width: video.width,
            height: video.height,
            duration_millis: video.duration_millis,
            file_name: file.name,
            mime_type: file.mime_type,
            size: file.size,
            is_spoiler: spoiler.is_some(),
            spoiler_reason: spoiler.and_then(|spoiler| spoiler.reason),
            is_me,
            timestamp_millis,
        }),
        _ => None,
    }
}

fn html_formatted_body(formatted: &FormattedBody) -> Option<String> {
    (formatted.format.as_str() == "org.matrix.custom.html").then(|| formatted.body.clone())
}

/// Media whose source cannot be read is `None`, which shows as its body.
/// What only the events say of the media is left to [`fill_media`].
fn message_content(msgtype: &MessageType) -> Option<MessageContent> {
    Some(match msgtype {
        MessageType::Notice(_) => MessageContent::Notice,
        MessageType::Emote(_) => MessageContent::Emote,
        MessageType::Image(_) => {
            let media = visual_media(msgtype)?;
            MessageContent::Image {
                image: ChatImageData {
                    source: media_source_json(media.source)?,
                    thumbnail_source: media.thumbnail_source.and_then(media_source_json),
                    blurhash: None,
                    width: media.width,
                    height: media.height,
                    file_name: Some(media.file_name.to_owned()),
                    mime_type: media.mime_type.map(str::to_owned),
                    size: media.size,
                    is_animated: None,
                },
                spoiler: None,
            }
        }
        MessageType::Video(_) => {
            let media = visual_media(msgtype)?;
            MessageContent::Video {
                file: visual_media_file(&media)?,
                video: video_data(&media, None, false),
                spoiler: None,
            }
        }
        MessageType::Audio(audio) if audio.voice.is_some() => MessageContent::Voice {
            audio: chat_audio_data(audio)?,
        },
        MessageType::Audio(audio) => MessageContent::Audio {
            audio: chat_audio_data(audio)?,
        },
        MessageType::File(file) => MessageContent::File {
            file: chat_file_data(file)?,
        },
        _ => MessageContent::Text,
    })
}

/// Thumbnails would flatten animated stickers, so only the original is
/// offered. A sticker's body describes it rather than naming a file.
fn sticker_content(sticker: &StickerEventContent) -> MessageContent {
    let Some(source) = media_source_json(&MediaSource::from(sticker.source.clone())) else {
        return MessageContent::Text;
    };
    MessageContent::Sticker {
        image: ChatImageData {
            source,
            thumbnail_source: None,
            blurhash: valid_blurhash(sticker.info.blurhash.as_deref()),
            width: sticker
                .info
                .width
                .and_then(|width| u32::try_from(width).ok()),
            height: sticker
                .info
                .height
                .and_then(|height| u32::try_from(height).ok()),
            file_name: None,
            mime_type: sticker.info.mimetype.clone(),
            size: sticker.info.size.map(u64::from),
            is_animated: None,
        },
    }
}

fn chat_audio_data(audio: &AudioMessageEventContent) -> Option<ChatAudioData> {
    let info = audio.info.as_deref();
    Some(ChatAudioData {
        source: media_source_json(&audio.source)?,
        mime_type: info.and_then(|info| info.mimetype.clone()),
        duration_millis: audio
            .audio
            .as_ref()
            .and_then(|details| duration_millis_u32(details.duration))
            .or_else(|| {
                info.and_then(|info| info.duration)
                    .and_then(duration_millis_u32)
            }),
        size: info.and_then(|info| info.size).map(u64::from),
        file_name: audio.filename().to_owned(),
        waveform: audio
            .audio
            .as_ref()
            .map(|details| {
                details
                    .waveform
                    .iter()
                    .map(|amplitude| u32::try_from(amplitude.get()).unwrap_or(0))
                    .collect()
            })
            .unwrap_or_default(),
    })
}

fn chat_file_data(file: &FileMessageEventContent) -> Option<ChatFileData> {
    let info = file.info.as_deref();
    Some(ChatFileData {
        source: media_source_json(&file.source)?,
        name: file.filename().to_owned(),
        mime_type: info.and_then(|info| info.mimetype.clone()),
        size: info.and_then(|info| info.size).map(u64::from),
    })
}

/// Videos are also offered as a downloadable file alongside their caption.
fn visual_media_file(media: &VisualMedia<'_>) -> Option<ChatFileData> {
    Some(ChatFileData {
        source: media_source_json(media.source)?,
        name: media.file_name.to_owned(),
        mime_type: media.mime_type.map(str::to_owned),
        size: media.size,
    })
}
