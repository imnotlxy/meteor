//! The commands of the messages domain.

use super::{
    Call, CommandResult, Routed,
    support::{UnitResultExt, non_blank, parse, unit},
};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{
    ComposerDraftData, ComposerDraftSlotData, ErrorCode, HubError, ImagePackImageData,
};
use meteor_matrix::error::Reported;
use meteor_matrix::{
    media::{
        AttachmentBytes, FileAttachment, ImageAttachment, KeepMetadata, VideoAttachment,
        VideoThumbnailFile, VoiceAttachment,
    },
    send::{OutgoingMentions, OutgoingText, PollDraft, RoomMessages, SendOutcome, SendTarget},
};
use ruma::{EventId, OwnedEventId, OwnedRoomId, RoomId, TransactionId};
use serde::Deserialize;
use serde_json::json;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TimelineArgs {
    room_id: String,
    #[serde(default)]
    thread_root_event_id: Option<String>,
}

impl TimelineArgs {
    fn target(&self) -> Result<SendTarget, HubError> {
        Ok(SendTarget {
            room_id: room_id(&self.room_id)?,
            thread_root: optional_event_id(self.thread_root_event_id.as_deref())?,
        })
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendMessageArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
    /// Mentions everyone in the room, as `@room` does.
    #[serde(default)]
    mentions_room: bool,
    reply_to_event_id: Option<String>,
    /// Sends an `m.emote`, which the composer's `/me` asks for.
    #[serde(default)]
    is_emote: bool,
}

impl SendMessageArgs {
    fn text(self) -> OutgoingText {
        OutgoingText {
            body: self.body,
            formatted_body: self.formatted_body,
            mentions: OutgoingMentions {
                user_ids: self.mentions,
                room: self.mentions_room,
            },
            is_emote: self.is_emote,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendImageArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    file_name: String,
    mime_type: String,
    /// Absent for images that only exist in memory, which come as the payload.
    source_path: Option<String>,
    width: u32,
    height: u32,
    reply_to_event_id: Option<String>,
    #[serde(default)]
    is_spoiler: bool,
    spoiler_reason: Option<String>,
    caption: Option<String>,
    #[serde(default)]
    send_original: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendAudioArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    file_name: String,
    mime_type: String,
    source_path: String,
    duration_millis: u32,
    reply_to_event_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendFileArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    file_name: String,
    mime_type: String,
    source_path: String,
    file_size: u64,
    caption: Option<String>,
    reply_to_event_id: Option<String>,
    #[serde(default)]
    is_temporary: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct VideoThumbnailArgs {
    path: String,
    mime_type: String,
    width: u32,
    height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendVideoArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    file_name: String,
    mime_type: String,
    source_path: String,
    file_size: u64,
    width: u32,
    height: u32,
    duration_millis: Option<u64>,
    thumbnail: Option<VideoThumbnailArgs>,
    caption: Option<String>,
    reply_to_event_id: Option<String>,
    #[serde(default)]
    is_temporary: bool,
    #[serde(default)]
    send_original: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendStickerArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    image: ImagePackImageData,
    reply_to_event_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EditMessageArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    event_id: String,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
    #[serde(default)]
    mentions_room: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomEventArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomTransactionArgs {
    transaction_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReportMessageArgs {
    room_id: String,
    event_id: String,
    reason: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ForwardMessagesArgs {
    source_room_id: String,
    source_event_ids: Vec<String>,
    target_room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ToggleReactionArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    event_id: String,
    key: String,
    /// Sent along when adding an image reaction (MSC4027).
    #[serde(default)]
    shortcode: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendPollArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    #[serde(flatten)]
    poll: PollFields,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PollFields {
    question: String,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
}

impl From<PollFields> for PollDraft {
    fn from(poll: PollFields) -> Self {
        Self {
            question: poll.question,
            answers: poll.answers,
            hide_results_until_closed: poll.hide_results_until_closed,
            max_selections: poll.max_selections,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct EditPollArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    poll_event_id: String,
    #[serde(flatten)]
    poll: PollFields,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PollArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    poll_event_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PollAnswerArgs {
    #[serde(flatten)]
    timeline: TimelineArgs,
    poll_event_id: String,
    answer_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DraftArgs {
    room_id: String,
    #[serde(default)]
    thread_root_event_id: Option<String>,
    #[serde(default)]
    slot: ComposerDraftSlotData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SaveDraftArgs {
    #[serde(flatten)]
    location: DraftArgs,
    draft: ComposerDraftData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomEventPreviewArgs {
    room_id: String,
    event_id: String,
}

fn room_id(room_id: &str) -> Result<OwnedRoomId, HubError> {
    RoomId::parse(room_id).map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))
}

fn event_id(event_id: &str) -> Result<OwnedEventId, HubError> {
    EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))
}

fn optional_event_id(id: Option<&str>) -> Result<Option<OwnedEventId>, HubError> {
    id.map(event_id).transpose()
}

/// Bound to the account the command was issued for: a write sent just before
/// the account changed must not land in the next one.
fn messages_of(call: &Call<'_>) -> Result<RoomMessages, HubError> {
    let session = call.account()?.session();
    session.map(RoomMessages::new).ok_or_else(|| {
        HubError::new(
            ErrorCode::SessionEnded,
            "The account has no running session",
        )
    })
}

async fn send_image(messages: RoomMessages, args: &str, payload: Vec<u8>) -> CommandResult {
    let args: SendImageArgs = parse(args)?;
    let target = args.timeline.target()?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    let source = match args.source_path {
        Some(path) => AttachmentBytes::File(path.into()),
        None => AttachmentBytes::Memory(payload),
    };
    let image = ImageAttachment {
        file_name: args.file_name,
        mime_type: args.mime_type,
        width: args.width,
        height: args.height,
        caption: non_blank(args.caption),
        send_original: args.send_original,
        spoiler: args.is_spoiler.then(|| non_blank(args.spoiler_reason)),
    };
    messages
        .send_image(&target, image, source, reply_to.as_deref())
        .await
        .map(|_| ())
        .unit()
}

async fn send_audio(messages: RoomMessages, args: &str) -> CommandResult {
    let args: SendAudioArgs = parse(args)?;
    let target = args.timeline.target()?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    let voice = VoiceAttachment {
        file_name: args.file_name,
        mime_type: args.mime_type,
        path: args.source_path.into(),
        duration_millis: args.duration_millis,
    };
    messages
        .send_voice(&target, voice, reply_to.as_deref())
        .await
        .map(|_| ())
        .unit()
}

async fn send_file(messages: RoomMessages, args: &str) -> CommandResult {
    let args: SendFileArgs = parse(args)?;
    let target = args.timeline.target()?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    let file = FileAttachment {
        file_name: args.file_name,
        mime_type: args.mime_type,
        path: args.source_path.into(),
        size: args.file_size,
        caption: non_blank(args.caption),
        is_temporary: args.is_temporary,
    };
    messages
        .send_file(&target, file, reply_to.as_deref())
        .await
        .map(|_| ())
        .unit()
}

async fn send_video(messages: RoomMessages, args: &str) -> CommandResult {
    let args: SendVideoArgs = parse(args)?;
    let target = args.timeline.target()?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    let video = VideoAttachment {
        file: FileAttachment {
            file_name: args.file_name,
            mime_type: args.mime_type,
            path: args.source_path.into(),
            size: args.file_size,
            caption: non_blank(args.caption),
            is_temporary: args.is_temporary,
        },
        width: args.width,
        height: args.height,
        duration_millis: args.duration_millis,
        thumbnail: args.thumbnail.map(|thumbnail| VideoThumbnailFile {
            path: thumbnail.path.into(),
            mime_type: thumbnail.mime_type,
            width: thumbnail.width,
            height: thumbnail.height,
        }),
        keep_metadata: if args.send_original {
            KeepMetadata::Always
        } else {
            KeepMetadata::Never
        },
    };
    messages
        .send_video(&target, video, reply_to.as_deref())
        .await
        .map(|_| ())
        .unit()
}

async fn send_message(messages: RoomMessages, args: &str) -> CommandResult {
    let args: SendMessageArgs = parse(args)?;
    let target = args.timeline.target()?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    messages.follow_room(&target);
    messages
        .send_text(&target, args.text(), reply_to.as_deref())
        .await
        .map(|_| ())
        .unit()
}

/// `send_message` of the headless protocol, whose caller wants the event.
async fn send_message_accepted(messages: RoomMessages, args: &str) -> CommandResult {
    let args: SendMessageArgs = parse(args)?;
    let target = args.timeline.target()?;
    let reply_to = optional_event_id(args.reply_to_event_id.as_deref())?;
    messages.follow_room(&target);
    match messages
        .send_text_and_wait(&target, args.text(), reply_to.as_deref())
        .await?
    {
        SendOutcome::Sent(event_id) => CommandOutput::json(&json!({ "eventId": event_id })),
        SendOutcome::Failed(failure) => Err(failure.failed("Failed to send message").into()),
        SendOutcome::Gone | SendOutcome::Waiting => Err(HubError::new(
            ErrorCode::Unknown,
            "The message was discarded",
        )),
    }
}

async fn run(messages: RoomMessages, name: &str, args: &str, payload: Vec<u8>) -> CommandResult {
    match name {
        "send_message" => send_message(messages, args).await,
        "send_image" => send_image(messages, args, payload).await,
        "send_audio" => send_audio(messages, args).await,
        "send_file" => send_file(messages, args).await,
        "send_video" => send_video(messages, args).await,
        "send_message_accepted" => send_message_accepted(messages, args).await,
        "send_sticker" => {
            let a: SendStickerArgs = parse(args)?;
            let reply_to = optional_event_id(a.reply_to_event_id.as_deref())?;
            messages
                .send_sticker(&a.timeline.target()?, &a.image, reply_to.as_deref())
                .await
                .unit()
        }
        "edit_message" => {
            let a: EditMessageArgs = parse(args)?;
            let text = OutgoingText {
                body: a.body,
                formatted_body: a.formatted_body,
                mentions: OutgoingMentions {
                    user_ids: a.mentions,
                    room: a.mentions_room,
                },
                is_emote: false,
            };
            messages
                .edit_message(&a.timeline.target()?, &event_id(&a.event_id)?, text)
                .await
                .unit()
        }
        "delete_message" => {
            let a: RoomEventArgs = parse(args)?;
            messages
                .delete_message(&a.timeline.target()?, &event_id(&a.event_id)?)
                .await
                .unit()
        }
        "retry_message" => {
            let a: RoomTransactionArgs = parse(args)?;
            messages
                .retry(<&TransactionId>::from(a.transaction_id.as_str()))
                .await
                .unit()
        }
        "discard_unsent_message" => {
            let a: RoomTransactionArgs = parse(args)?;
            messages
                .discard(<&TransactionId>::from(a.transaction_id.as_str()))
                .await
                .unit()
        }
        "report_message" => {
            let a: ReportMessageArgs = parse(args)?;
            messages
                .report_message(&room_id(&a.room_id)?, &event_id(&a.event_id)?, a.reason)
                .await
                .unit()
        }
        "forward_messages" => {
            let a: ForwardMessagesArgs = parse(args)?;
            let source = room_id(&a.source_room_id)?;
            let forwarded = messages
                .forward_messages(&source, &a.source_event_ids, &a.target_room_ids)
                .await?;
            CommandOutput::json(&forwarded)
        }
        "toggle_reaction" => {
            let a: ToggleReactionArgs = parse(args)?;
            let added = messages
                .toggle_reaction(
                    &a.timeline.target()?,
                    &event_id(&a.event_id)?,
                    &a.key,
                    a.shortcode.as_deref(),
                )
                .await?;
            CommandOutput::json(&added)
        }
        "send_poll" => {
            let a: SendPollArgs = parse(args)?;
            messages
                .send_poll(&a.timeline.target()?, a.poll.into())
                .await
                .unit()
        }
        "edit_poll" => {
            let a: EditPollArgs = parse(args)?;
            let outcome = messages
                .edit_poll(
                    &a.timeline.target()?,
                    &event_id(&a.poll_event_id)?,
                    a.poll.into(),
                )
                .await?;
            CommandOutput::json(&outcome)
        }
        "end_poll" => {
            let a: PollArgs = parse(args)?;
            messages
                .end_poll(&a.timeline.target()?, &event_id(&a.poll_event_id)?)
                .await
                .unit()
        }
        "toggle_poll_answer" => {
            let a: PollAnswerArgs = parse(args)?;
            messages
                .toggle_poll_answer(
                    &a.timeline.target()?,
                    &event_id(&a.poll_event_id)?,
                    a.answer_id,
                )
                .await
                .map(|_| ())
                .unit()
        }
        "load_composer_draft" => {
            let a: DraftArgs = parse(args)?;
            let thread = optional_event_id(a.thread_root_event_id.as_deref())?;
            let draft = messages
                .queue()
                .load_draft(&room_id(&a.room_id)?, thread.as_deref(), a.slot)
                .await?;
            CommandOutput::json(&draft)
        }
        "save_composer_draft" => {
            let a: SaveDraftArgs = parse(args)?;
            let location = a.location;
            let thread = optional_event_id(location.thread_root_event_id.as_deref())?;
            messages
                .queue()
                .save_draft(
                    &room_id(&location.room_id)?,
                    thread.as_deref(),
                    location.slot,
                    a.draft,
                )
                .await
                .unit()
        }
        "room_event_preview" => {
            let a: RoomEventPreviewArgs = parse(args)?;
            let preview = messages
                .event_preview(&room_id(&a.room_id)?, &event_id(&a.event_id)?)
                .await?;
            CommandOutput::json(&preview)
        }
        _ => unit(),
    }
}

const COMMANDS: &[&str] = &[
    "send_message",
    "send_message_accepted",
    "send_image",
    "send_audio",
    "send_file",
    "send_video",
    "send_sticker",
    "edit_message",
    "delete_message",
    "retry_message",
    "discard_unsent_message",
    "report_message",
    "forward_messages",
    "toggle_reaction",
    "send_poll",
    "edit_poll",
    "end_poll",
    "toggle_poll_answer",
    "load_composer_draft",
    "save_composer_draft",
    "room_event_preview",
];

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    if !COMMANDS.contains(&call.name) {
        return Err(call);
    }
    Ok(Box::pin(async move {
        let messages = messages_of(&call)?;
        run(messages, call.name, call.args, call.payload).await
    }))
}
