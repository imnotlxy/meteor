//! The contents of what the composer and the message menu send.
//!
//! Everything here is a pure function of what the user asked for and of the
//! events it refers to, so these rules hold whatever carries the content out.

use meteor_dto::HubError;
use meteor_rules::{
    content::message_type_supports_edit, html::plain_text_html, reactions::SHORTCODE_FIELD,
};
use ruma::{
    EventId, OwnedEventId, OwnedUserId, TransactionId, UInt, UserId,
    events::{
        Mentions,
        poll::{
            start::PollKind,
            unstable_end::UnstablePollEndEventContent,
            unstable_response::UnstablePollResponseEventContent,
            unstable_start::{
                NewUnstablePollStartEventContent, ReplacementUnstablePollStartEventContent,
                UnstablePollAnswer, UnstablePollAnswers, UnstablePollStartContentBlock,
                UnstablePollStartEventContent,
            },
        },
        relation::Thread,
        room::message::{
            AddMentions, FormattedBody, ForwardThread, MessageType, ReplacementMetadata,
            ReplyMetadata, ReplyWithinThread, RoomMessageEventContent,
            RoomMessageEventContentWithoutRelation,
        },
    },
};
use serde_json::{Value, json};

/// MSC3381 allows no more.
const MAX_POLL_ANSWERS: usize = 20;

/// A message the composer sends.
pub struct OutgoingText {
    pub body: String,
    pub formatted_body: Option<String>,
    pub mentions: OutgoingMentions,
    pub is_emote: bool,
}

/// Whom a message the composer sends mentions: the users picked by name and,
/// with `room`, everyone in the room through `@room`.
#[derive(Default)]
pub struct OutgoingMentions {
    pub user_ids: Vec<String>,
    pub room: bool,
}

pub(super) fn message_content(text: OutgoingText) -> RoomMessageEventContent {
    let OutgoingText {
        body,
        formatted_body,
        mentions,
        is_emote,
    } = text;
    let content = match (formatted_body, is_emote) {
        (Some(html), false) => RoomMessageEventContent::text_html(body, html),
        (None, false) => RoomMessageEventContent::text_plain(body),
        (Some(html), true) => RoomMessageEventContent::emote_html(body, html),
        (None, true) => RoomMessageEventContent::emote_plain(body),
    };
    content.add_mentions(mentions_of(&mentions))
}

/// Empty rather than absent without mentions: receivers fall back to matching
/// display names in the body when an event has no `m.mentions` at all.
fn mentions_of(mentions: &OutgoingMentions) -> Mentions {
    let mut of = Mentions::with_user_ids(
        mentions
            .user_ids
            .iter()
            .filter_map(|id| UserId::parse(id.as_str()).ok()),
    );
    of.room = mentions.room;
    of
}

/// What a reply has to know of the event it answers.
pub(super) struct RepliedTo {
    pub event_id: OwnedEventId,
    pub sender: OwnedUserId,
    /// The thread the event is in.
    pub thread_root: Option<OwnedEventId>,
}

impl RepliedTo {
    fn metadata<'a>(&'a self, thread: Option<&'a Thread>) -> ReplyMetadata<'a> {
        ReplyMetadata::new(&self.event_id, &self.sender, thread)
    }
}

/// How a message relates to the timeline it was written in.
pub(super) enum Placement {
    /// In the room's own timeline, or in reply to an event of it, which keeps
    /// the message in that event's thread.
    Room { reply_to: Option<RepliedTo> },
    /// In a thread: `reply_to` is an explicit reply, and otherwise
    /// `latest` is what clients without threads show it as a reply to.
    Thread {
        root: OwnedEventId,
        reply_to: Option<RepliedTo>,
        latest: RepliedTo,
    },
}

/// Puts `content` where `placement` says. A reply mentions the sender of what
/// it answers, other than `own_user_id`, who can't notify themselves.
pub(super) fn placed_message(
    content: RoomMessageEventContent,
    own_user_id: &UserId,
    placement: Placement,
) -> RoomMessageEventContent {
    let content: RoomMessageEventContentWithoutRelation = content.into();
    let mention = |replied: &RepliedTo| match replied.sender == own_user_id {
        true => AddMentions::No,
        false => AddMentions::Yes,
    };
    match placement {
        Placement::Room { reply_to: None } => content.with_relation(None),
        Placement::Room {
            reply_to: Some(replied),
        } => {
            let thread = replied
                .thread_root
                .clone()
                .map(|root| Thread::plain(root, replied.event_id.clone()));
            content.make_reply_to(
                replied.metadata(thread.as_ref()),
                ForwardThread::Yes,
                mention(&replied),
            )
        }
        Placement::Thread {
            root,
            reply_to,
            latest,
        } => {
            let thread = Thread::plain(root, latest.event_id.clone());
            let (replied, within) = match &reply_to {
                Some(replied) => (replied, ReplyWithinThread::Yes),
                None => (&latest, ReplyWithinThread::No),
            };
            content.make_for_thread(replied.metadata(Some(&thread)), within, mention(replied))
        }
    }
}

/// What a poll or sticker gets instead of [`placed_message`], which only
/// messages can take: in a thread, the relation alone.
pub(super) fn thread_relation(root: &EventId, latest: &EventId) -> Value {
    json!({
        "rel_type": "m.thread",
        "event_id": root,
        "is_falling_back": true,
        "m.in_reply_to": { "event_id": latest },
    })
}

/// Why an event can't be edited, as the user asked for it.
fn invalid(message: &str) -> HubError {
    HubError::invalid(message)
}

/// The edit of `original`, which `event_id` names, keeping its msgtype:
/// text-like messages get a new body, while media messages only get a new
/// caption so the attachment itself is preserved. An empty caption removes it.
///
/// An edit only notifies who it newly mentions, as `original` notified the
/// others already.
pub(super) fn edited_message(
    event_id: &EventId,
    original: RoomMessageEventContent,
    body: &str,
    formatted_body: Option<String>,
    mentions: &OutgoingMentions,
) -> Result<RoomMessageEventContent, HubError> {
    let msgtype = &original.msgtype;
    if !message_type_supports_edit(msgtype) {
        return Err(invalid("This message type cannot be edited"));
    }
    let new_mentions = mentions_of(mentions);
    let metadata = ReplacementMetadata::new(event_id.to_owned(), original.mentions.clone());
    // Without HTML of its own, a plain edit's `* ` fallback gets an empty
    // `formatted_body`, and that `* ` is all some clients and pushes show.
    let html = || {
        formatted_body
            .clone()
            .unwrap_or_else(|| plain_text_html(body))
    };
    let text = match msgtype {
        MessageType::Text(_) => RoomMessageEventContentWithoutRelation::text_html(body, html()),
        MessageType::Emote(_) => RoomMessageEventContentWithoutRelation::emote_html(body, html()),
        MessageType::Notice(_) => RoomMessageEventContentWithoutRelation::notice_html(body, html()),
        _ => {
            let mut media = original;
            set_caption(&mut media, body, formatted_body);
            media.mentions = Some(new_mentions);
            return Ok(media.make_replacement(metadata));
        }
    };
    if body.is_empty() {
        return Err(invalid("Edited message cannot be empty"));
    }
    Ok(text.add_mentions(new_mentions).make_replacement(metadata))
}

/// A body next to a file name is a caption, and without one the body is the
/// file name.
fn set_caption(content: &mut RoomMessageEventContent, body: &str, html: Option<String>) {
    let caption = (!body.is_empty()).then(|| body.to_owned());
    let formatted = caption.as_ref().and(html).map(FormattedBody::html);
    macro_rules! set {
        ($media:expr) => {{
            let file_name = $media.filename().to_owned();
            match caption {
                Some(caption) => {
                    $media.filename = Some(file_name);
                    $media.body = caption;
                }
                None => {
                    $media.filename = None;
                    $media.body = file_name;
                }
            }
            $media.formatted = formatted;
        }};
    }
    match &mut content.msgtype {
        MessageType::Audio(media) => set!(media),
        MessageType::File(media) => set!(media),
        MessageType::Image(media) => set!(media),
        MessageType::Video(media) => set!(media),
        _ => {}
    }
}

/// `answer_id` names each of the trimmed answers.
fn poll_block(
    question: &str,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
    mut answer_id: impl FnMut(usize, &str) -> String,
) -> Result<UnstablePollStartContentBlock, HubError> {
    let question = question.trim();
    if question.is_empty() {
        return Err(invalid("Poll question cannot be empty"));
    }
    let answers: Vec<_> = answers
        .into_iter()
        .map(|answer| answer.trim().to_owned())
        .filter(|answer| !answer.is_empty())
        .take(MAX_POLL_ANSWERS)
        .enumerate()
        .map(|(index, answer)| UnstablePollAnswer::new(answer_id(index, &answer), answer))
        .collect();
    if answers.len() < 2 {
        return Err(invalid("A poll needs at least two answers"));
    }
    // Clamped, as the poll could otherwise never be answered in full.
    let max_selections = max_selections.clamp(1, answers.len() as u32);
    let answers = UnstablePollAnswers::try_from(answers)
        .map_err(|_| invalid("A poll can contain between 1 and 20 answers"))?;
    let mut poll = UnstablePollStartContentBlock::new(question, answers);
    poll.kind = match hide_results_until_closed {
        true => PollKind::Undisclosed,
        false => PollKind::Disclosed,
    };
    poll.max_selections = UInt::from(max_selections);
    Ok(poll)
}

fn poll_fallback_text(poll: &UnstablePollStartContentBlock) -> String {
    let mut text = format!("Poll: {}", poll.question.text);
    for (index, answer) in poll.answers.iter().enumerate() {
        text.push_str(&format!("\n{}. {}", index + 1, answer.text));
    }
    text
}

/// What a poll asks, for [`new_poll`] and [`edited_poll`].
pub struct PollDraft {
    pub question: String,
    pub answers: Vec<String>,
    pub hide_results_until_closed: bool,
    pub max_selections: u32,
}

pub(super) fn new_poll(draft: PollDraft) -> Result<UnstablePollStartEventContent, HubError> {
    let poll = poll_block(
        &draft.question,
        draft.answers,
        draft.hide_results_until_closed,
        draft.max_selections,
        |index, _| format!("meteor-answer-{index}"),
    )?;
    let text = poll_fallback_text(&poll);
    Ok(NewUnstablePollStartEventContent::plain_text(text, poll).into())
}

/// An answer whose text is unchanged keeps its id, so a vote that crosses the
/// edit still counts for it; a new or reworded answer gets a fresh id, so such
/// a vote can never count for an answer it was not cast for.
/// `original_answers` are (id, text) pairs.
pub(super) fn edited_poll(
    poll_event_id: &EventId,
    mut original_answers: Vec<(String, String)>,
    draft: PollDraft,
) -> Result<UnstablePollStartEventContent, HubError> {
    let poll = poll_block(
        &draft.question,
        draft.answers,
        draft.hide_results_until_closed,
        draft.max_selections,
        |_, text| {
            let same = original_answers
                .iter()
                .position(|(_, original_text)| original_text == text);
            match same {
                Some(position) => original_answers.swap_remove(position).0,
                None => format!("meteor-answer-{}", TransactionId::new()),
            }
        },
    )?;
    let text = poll_fallback_text(&poll);
    let replacement =
        ReplacementUnstablePollStartEventContent::plain_text(text, poll, poll_event_id.to_owned());
    Ok(replacement.into())
}

pub(super) fn poll_end(poll_event_id: OwnedEventId) -> UnstablePollEndEventContent {
    UnstablePollEndEventContent::new("Poll ended", poll_event_id)
}

/// The user's whole choice, which replaces their earlier one. An empty choice
/// withdraws their vote, as MSC3381 counts a response without a valid answer
/// as none.
pub(super) fn poll_vote(
    poll_event_id: OwnedEventId,
    answer_ids: Vec<String>,
) -> UnstablePollResponseEventContent {
    let answer_ids = answer_ids
        .into_iter()
        .map(|answer_id| answer_id.trim().to_owned())
        .filter(|answer_id| !answer_id.is_empty())
        .collect();
    UnstablePollResponseEventContent::new(answer_ids, poll_event_id)
}

/// `shortcode` goes with custom image reactions, as MSC4027 has it.
pub(super) fn reaction(target: &EventId, key: &str, shortcode: Option<&str>) -> Value {
    let mut content = json!({
        "m.relates_to": { "rel_type": "m.annotation", "event_id": target, "key": key },
    });
    if let Some(shortcode) = shortcode {
        content[SHORTCODE_FIELD] = shortcode.into();
    }
    content
}

/// Points the relation of `content` at the event its target became.
pub(super) fn relate_to(content: &mut Value, target: &EventId) {
    content["m.relates_to"]["event_id"] = target.as_str().into();
}

#[cfg(test)]
#[path = "content_tests.rs"]
mod tests;
