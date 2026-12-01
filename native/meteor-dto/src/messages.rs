use super::{
    CallIntentData, LinkPreviewData, MessageDocumentData, MessageEmoteDocumentData,
    MessagePreviewData, RoomEventData,
};
use crate::Dart;
use crate::error::ErrorCode;
use serde::{Deserialize, Serialize};
use std::sync::Arc;

/// A local copy of a message's media, kept in the cache until `lease` is
/// released.
#[derive(Debug, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "MediaFileGrant")]
pub struct MediaFileLease {
    pub path: String,
    pub lease: u64,
}

#[derive(Clone, Copy, Deserialize, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub enum RoomMediaPageDirection {
    Older,
    Newer,
}

/// An image message reference used by the room media gallery.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomMediaItemData {
    pub message_id: String,
    pub image_source: String,
    pub image_thumbnail_source: Option<String>,
    /// Already validated, so Dart can decode it without further checks.
    pub image_blurhash: Option<String>,
    pub image_width: Option<u32>,
    pub image_height: Option<u32>,
    /// What saving the image names the file, and what it says of itself.
    pub image_file_name: Option<String>,
    pub image_mime_type: Option<String>,
    pub image_size: Option<u64>,
    /// MSC4193 spoiler; such images stay out of the gallery until revealed.
    #[dart(default = "false")]
    pub is_spoiler: bool,
    /// Sent by the user, whose own media always shows.
    #[dart(default = "false")]
    pub is_me: bool,
    #[dart(name = "timestamp", reads_as = "DateTime")]
    pub timestamp_millis: i64,
}

/// One page of the room media gallery.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomMediaPageData {
    pub items: Vec<RoomMediaItemData>,
    pub reached_boundary: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum RoomMediaKind {
    Image,
    Video,
}

/// An image or video in the room media grid, read straight from the room's
/// history rather than from the open timeline.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomMediaHistoryItemData {
    pub event_id: String,
    pub kind: RoomMediaKind,
    /// The image itself, or the video file.
    pub source: String,
    /// For videos this is the only picture there is: servers cannot
    /// thumbnail videos.
    pub thumbnail_source: Option<String>,
    /// Already validated, so Dart can decode it without further checks.
    pub blurhash: Option<String>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    #[dart(name = "duration", reads_as = "Duration")]
    pub duration_millis: Option<u32>,
    pub file_name: String,
    pub mime_type: Option<String>,
    pub size: Option<u64>,
    #[dart(default = "false")]
    pub is_spoiler: bool,
    pub spoiler_reason: Option<String>,
    /// Sent by the user, whose own media always shows.
    #[dart(default = "false")]
    pub is_me: bool,
    #[dart(name = "timestamp", reads_as = "DateTime")]
    pub timestamp_millis: i64,
}

/// One page of the room media grid, newest first.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomMediaHistoryPageData {
    /// Newest first.
    pub items: Vec<RoomMediaHistoryItemData>,
    /// Continues with older media; absent once the room's start is reached.
    pub next_token: Option<String>,
}

/// What a message carries, as message search filters it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(root)]
pub enum MessageContentKind {
    /// Text, notices and emotes.
    Text,
    Image,
    Video,
    /// Files, and audio that is not a voice message.
    File,
    /// MSC3245 voice messages only; other audio is a [`Self::File`].
    Voice,
}

/// One page of a room message search.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct MessageSearchPage {
    pub messages: Vec<ChatMessageData>,
    pub reached_start: bool,
    /// Continues a search the homeserver ran or of the local index; `None`
    /// once it has ended.
    pub server_next_batch: Option<String>,
    /// Whether the homeserver ran the search, whose pages then continue from
    /// `server_next_batch` rather than from an anchor message.
    #[dart(default = "false")]
    pub searched_on_server: bool,
    /// Whether the local index of an encrypted room answered, which only
    /// knows the messages this device decrypted. Its pages continue the way
    /// the server's do.
    #[dart(default = "false")]
    pub searched_index: bool,
}

/// A message a search of all rooms found, and the room it is in.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GlobalMessageSearchResult {
    pub room_id: String,
    pub message: ChatMessageData,
}

/// One page of a message search of all rooms, newest first.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct GlobalMessageSearchPage {
    pub results: Vec<GlobalMessageSearchResult>,
    /// Asks for the next page; `None` once the search has ended.
    pub cursor: Option<String>,
    /// Whether the rooms without encryption were searched in what this device
    /// holds of them rather than on the homeserver.
    #[dart(default = "false")]
    pub searched_stored_messages: bool,
    /// Whether there are encrypted rooms this search could not look into:
    /// their index is out of use, or cannot look for a term such as this.
    #[dart(default = "false")]
    pub skipped_encrypted_rooms: bool,
    /// Whether this page is the first of the search started over, the rooms
    /// having changed under it: it takes the place of the pages before it.
    #[dart(default = "false")]
    pub restarted: bool,
}

/// A warning about the authenticity of a message in an encrypted room.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageShield {
    pub colour: ShieldColour,
    pub code: ShieldCode,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ShieldColour {
    Grey,
    Red,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ShieldCode {
    AuthenticityNotGuaranteed,
    UnknownDevice,
    UnsignedDevice,
    UnverifiedIdentity,
    VerificationViolation,
    MismatchedSender,
    SentInClear,
}

/// How much of an encrypted room's history its local index covers.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct SearchIndexCoverageData {
    /// When the oldest indexed message was sent, in Unix milliseconds.
    #[dart(reads_as = "DateTime")]
    pub oldest_indexed: Option<i64>,
    /// Whether nothing older is left to fetch from the server.
    #[dart(default = "false")]
    pub history_complete: bool,
    /// Whether older messages are being fetched right now.
    #[dart(default = "false")]
    pub backfilling: bool,
}

/// Narrows message search; empty lists and absent bounds match everything.
#[derive(Clone, Debug, Default, Deserialize, Dart)]
#[serde(rename_all = "camelCase", default, deny_unknown_fields)]
#[dart(external = "models/message_search_filter.dart")]
pub struct MessageSearchFilterData {
    pub sender_ids: Vec<String>,
    /// Inclusive.
    pub from_millis: Option<i64>,
    /// Exclusive, so a day range ends at the start of the following day.
    pub until_millis: Option<i64>,
    pub kinds: Vec<MessageContentKind>,
}

/// A message of a timeline. Also served to Dart pre-encoded through the
/// snapshots of `meteor_timeline::snapshot`, which its generated
/// `ChatMessage.fromJson` reads item by item.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct ChatMessageData {
    pub id: String,
    pub event_id: Option<String>,
    pub sender_id: String,
    pub sender_name: String,
    pub sender_avatar_url: Option<String>,
    /// The text, a media caption, a sticker's description or a poll's
    /// question. Empty for system events and undecryptable messages, which
    /// Dart words from `content` in the current locale.
    pub body: String,
    /// The HTML of `body`, for text and media captions.
    pub formatted_body: Option<String>,
    /// What a bubble lays out of `formatted_body`, which Dart never reads as
    /// HTML: the document is there whenever the HTML is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub document: Option<Arc<MessageDocumentData>>,
    /// What a bubble lays out of the `formatted_body` of an emote, whose
    /// sender Dart writes in front of it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub emote_document: Option<Arc<MessageEmoteDocumentData>>,
    #[dart(default = "TextContent.text")]
    pub content: MessageContent,
    /// What speaks against the authenticity of this message. Tools read it;
    /// the app does not show it yet.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[dart(skip)]
    pub shield: Option<MessageShield>,
    #[dart(name = "timestamp", reads_as = "DateTime")]
    pub timestamp_millis: i64,
    #[dart(default = "false")]
    pub is_me: bool,
    #[dart(default = "false")]
    pub can_delete: bool,
    #[dart(default = "false")]
    pub can_edit: bool,
    #[dart(default = "false")]
    pub can_forward: bool,
    #[dart(default = "false")]
    pub is_pinned: bool,
    /// Combines the power level for `m.room.pinned_events` with whether the
    /// event itself can be pinned (a remote, non-state, unredacted event).
    #[dart(default = "false")]
    pub can_pin: bool,
    /// Combines the power level for `m.reaction` with whether the event
    /// itself takes reactions (a remote, non-state, unredacted event).
    #[dart(default = "false")]
    pub can_react: bool,
    #[dart(default = "false")]
    pub is_edited: bool,
    /// The edit event the bubble shows; `None` while that edit is a local
    /// echo, so the edit history never labels an older version as current.
    pub latest_edit_event_id: Option<String>,
    #[dart(default = "const []")]
    pub reactions: Vec<ChatMessageReactionData>,
    /// Public read receipts of other users on this event, for the timeline
    /// (main or thread) it is projected into.
    #[dart(default = "const []")]
    pub read_receipts: Vec<ChatReadReceiptData>,
    pub reply_to_event_id: Option<String>,
    /// What is known of the replied-to message, which the reply block
    /// shows when that message is not loaded itself.
    pub reply_details: Option<ChatReplyDetailsData>,
    /// Set on thread roots in the room's main timeline.
    pub thread_summary: Option<ChatThreadSummaryData>,
    /// `None` once the server has acknowledged the event.
    #[dart(lenient)]
    pub send_state: Option<ChatMessageSendState>,
    /// Why a failed local echo is held back, where the user has more to do
    /// about it than to retry or delete.
    pub send_failure: Option<ChatSendFailureData>,
    /// A change of this message, like an edit, that failed to send and
    /// waits for the user to retry or delete it.
    pub failed_change: Option<ChatFailedChangeData>,
    /// Identifies a local echo for retry/discard until the remote echo arrives.
    pub transaction_id: Option<String>,
    /// The room list preview when this is the room's last message; Dart
    /// renders bubbles from the fields above instead.
    #[serde(skip)]
    pub preview: MessagePreviewData,
    /// Someone else's message that mentions the user or matches one of their
    /// keyword push rules, as it reads now. A notification for it is a
    /// mention regardless of older unread mentions in the room.
    #[dart(default = "false")]
    pub is_highlighted: bool,
    /// The previews of the links in the message that the sender's client
    /// bundled (MSC4095). `None` where it bundled none, so the homeserver may
    /// be asked; empty where the sender wants no previews shown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_previews: Option<Vec<LinkPreviewData>>,
    /// `None` for anything search filters by kind never find, like stickers,
    /// polls and undecryptable events.
    #[serde(skip)]
    pub content_kind: Option<MessageContentKind>,
}

/// What kind of message it is, with what only that kind carries.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(tag = "kind", rename_all = "camelCase")]
#[dart(external = "models/chat_message.dart")]
pub enum MessageContent {
    /// Also media whose source cannot be read and message types this client
    /// does not know: the spec has those shown as their body.
    Text,
    /// `m.notice`, sent by bots and bridges.
    Notice,
    /// `m.emote`, written as an action of the sender.
    Emote,
    Image {
        image: ChatImageData,
        spoiler: Option<ChatSpoilerData>,
    },
    /// Renders without a bubble; the body describes it.
    Sticker {
        image: ChatImageData,
    },
    Video {
        file: ChatFileData,
        video: ChatVideoData,
        spoiler: Option<ChatSpoilerData>,
    },
    Audio {
        audio: ChatAudioData,
    },
    /// MSC3245 voice messages.
    Voice {
        audio: ChatAudioData,
    },
    File {
        file: ChatFileData,
    },
    Poll {
        poll: ChatPollData,
    },
    /// The item of a call, which stands for all the events of it.
    Call {
        call: ChatCallData,
    },
    /// A state event shown as a system line.
    RoomEvent {
        event: RoomEventData,
    },
    /// A deleted message. Dart decides whether to show it, so the setting
    /// applies to an open timeline without rebuilding it.
    Redacted {
        redaction: ChatRedactionData,
    },
    UnableToDecrypt,
}

impl MessageContent {
    /// System messages tell of the room rather than say something, so they
    /// cannot be deleted, edited or pinned.
    pub fn is_system(&self) -> bool {
        matches!(
            self,
            Self::Call { .. } | Self::RoomEvent { .. } | Self::Redacted { .. }
        )
    }

    pub fn poll(&self) -> Option<&ChatPollData> {
        match self {
            Self::Poll { poll } => Some(poll),
            _ => None,
        }
    }

    /// The picture of an image or a sticker.
    pub fn image(&self) -> Option<&ChatImageData> {
        match self {
            Self::Image { image, .. } | Self::Sticker { image } => Some(image),
            _ => None,
        }
    }

    /// The file of a file or a video.
    pub fn file(&self) -> Option<&ChatFileData> {
        match self {
            Self::File { file } | Self::Video { file, .. } => Some(file),
            _ => None,
        }
    }

    pub fn audio(&self) -> Option<&ChatAudioData> {
        match self {
            Self::Audio { audio } | Self::Voice { audio } => Some(audio),
            _ => None,
        }
    }

    pub fn video(&self) -> Option<&ChatVideoData> {
        match self {
            Self::Video { video, .. } => Some(video),
            _ => None,
        }
    }

    pub fn spoiler(&self) -> Option<&ChatSpoilerData> {
        match self {
            Self::Image { spoiler, .. } | Self::Video { spoiler, .. } => spoiler.as_ref(),
            _ => None,
        }
    }

    pub fn call(&self) -> Option<&ChatCallData> {
        match self {
            Self::Call { call } => Some(call),
            _ => None,
        }
    }

    pub fn room_event(&self) -> Option<&RoomEventData> {
        match self {
            Self::RoomEvent { event } => Some(event),
            _ => None,
        }
    }

    pub fn redaction(&self) -> Option<&ChatRedactionData> {
        match self {
            Self::Redacted { redaction } => Some(redaction),
            _ => None,
        }
    }
}

/// An image or a sticker.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(root)]
pub struct ChatImageData {
    /// `MediaSource` JSON, which Dart hands back to the media commands.
    pub source: String,
    pub thumbnail_source: Option<String>,
    /// Already validated, so Dart can decode it without further checks.
    pub blurhash: Option<String>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    /// What saving the image names the file; `None` for stickers.
    pub file_name: Option<String>,
    pub mime_type: Option<String>,
    pub size: Option<u64>,
    /// MSC4230: whether the sender says the image is animated; `None` when
    /// it did not say, which leaves it to the mimetype.
    pub is_animated: Option<bool>,
}

/// MSC4193: the image or video must stay hidden until the user reveals it.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(external = "models/chat_message.dart")]
pub struct ChatSpoilerData {
    pub reason: Option<String>,
}

/// A file to download, or the file of a video.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct ChatFileData {
    pub source: String,
    pub name: String,
    pub mime_type: Option<String>,
    pub size: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(root)]
pub struct ChatAudioData {
    pub source: String,
    pub mime_type: Option<String>,
    #[dart(name = "duration", reads_as = "Duration")]
    pub duration_millis: Option<u32>,
    pub size: Option<u64>,
    /// What saving the audio names the file.
    pub file_name: String,
    #[dart(default = "const []")]
    pub waveform: Vec<u32>,
}

/// One call of the room, as its events tell it.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct ChatCallData {
    pub intent: Option<CallIntentData>,
    pub outcome: ChatCallOutcomeData,
    /// The user started it.
    #[dart(default = "false")]
    pub is_outgoing: bool,
    /// Nobody left it last and no later call followed: whether it still
    /// goes on is up to the room's live call, which knows the time.
    #[dart(default = "false")]
    pub is_open: bool,
    #[dart(name = "startedAt", reads_as = "DateTime")]
    pub started_at_millis: i64,
    /// When the last member left; `None` while it may go on, and for a call
    /// whose members ran out without leaving.
    #[dart(name = "endedAt", reads_as = "DateTime")]
    pub ended_at_millis: Option<i64>,
    /// In the order they first joined.
    #[dart(default = "const []")]
    pub participants: Vec<ChatCallParticipantData>,
    /// The others who declined it.
    #[dart(default = "const []")]
    pub decliners: Vec<ChatCallParticipantData>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct ChatCallParticipantData {
    pub user_id: String,
    pub name: String,
    pub avatar_url: Option<String>,
    #[dart(default = "false")]
    pub is_me: bool,
}

/// How a call went for the user.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub enum ChatCallOutcomeData {
    /// The user was in it with someone, or nobody asked anyone in.
    Ended,
    /// It rang for the user, who never joined nor declined it.
    Missed,
    /// The user declined it.
    Declined,
    /// The user called and the others declined.
    DeclinedByOthers,
    /// The user called and nobody else came or declined.
    NoAnswer,
}

/// What a video message shows before it is downloaded.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct ChatVideoData {
    /// The video's own still frame, the only picture a video can have:
    /// servers cannot thumbnail videos.
    pub thumbnail_source: Option<String>,
    /// Already validated, so Dart can decode it without further checks.
    pub blurhash: Option<String>,
    pub duration_millis: Option<u32>,
    /// Lets the timeline size the video's place before its frame loads.
    pub width: Option<u32>,
    pub height: Option<u32>,
    /// Marked by the sender as a GIF-like clip meant to loop silently, as
    /// bridges mark the videos they convert from GIFs.
    pub loops: bool,
}

/// Delivery state of an outgoing local echo; `null` on [ChatMessage] means the
/// server has acknowledged the event.
///
/// [waiting] means the room's send queue is paused, e.g. after a transient
/// failure; it resumes on its own, so it is not shown as an error.
#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ChatMessageSendState {
    Sending,
    /// Queued behind a paused room send queue; it resumes on its own after a
    /// transient failure, or once the user retries or discards a wedged one.
    Waiting,
    Failed,
}

/// Why a local echo is held back.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(tag = "kind", rename_all = "camelCase")]
#[dart(external = "models/chat_message.dart")]
pub enum ChatSendFailureData {
    /// Members the user verified have a new identity, and get no key for it.
    VerifiedIdentityChanged { users: Vec<ChangedIdentityData> },
}

/// A change of a message, like an edit, that failed to send. It has no bubble
/// of its own, so the message it changes offers to retry or discard it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatFailedChangeData {
    /// The send queue row to retry or discard.
    pub transaction_id: String,
    pub failure: Option<ChatSendFailureData>,
}

/// A member as the room named them when their identity held a message back.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(root)]
pub struct ChangedIdentityData {
    pub user_id: String,
    pub display_name: String,
}

/// Represents a Matrix poll embedded in a chat message.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(root)]
pub struct ChatPollData {
    pub question: String,
    pub answers: Vec<ChatPollAnswerData>,
    /// None while the results are hidden.
    pub total_votes: Option<u32>,
    /// Whether anyone voted, even while the results are hidden: a poll can
    /// only be edited until the first vote.
    #[dart(default = "false")]
    pub has_votes: bool,
    #[dart(default = "1")]
    pub max_selections: u32,
    /// Not MSC3381 `disclosed`: results stay hidden until the poll ends.
    #[dart(default = "false")]
    pub hide_results_until_closed: bool,
    #[dart(default = "true")]
    pub results_visible: bool,
    #[dart(default = "false")]
    pub is_closed: bool,
}

/// A single answer option in a poll message.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct ChatPollAnswerData {
    pub id: String,
    pub text: String,
    /// None while the results are hidden.
    pub vote_count: Option<u32>,
    #[dart(default = "false")]
    pub is_selected: bool,
    /// Who chose this answer, the user first; empty while the results are
    /// hidden.
    #[dart(default = "const []")]
    pub voters: Vec<ChatPollVoterData>,
}

#[derive(Clone, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct ChatPollVoterData {
    pub user_id: String,
    #[dart(default = "false")]
    pub is_me: bool,
}

/// What became of an edit of a poll; a poll only takes one while it is open
/// and nobody has voted.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub enum PollEditOutcome {
    Sent,
    /// Someone voted meanwhile, and the answers they chose must stay.
    HasVotes,
    Ended,
}

/// A grouped emoji reaction attached to a chat message.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct ChatMessageReactionData {
    pub key: String,
    /// MSC4027 shortcode of a custom image reaction, e.g. `:party:`.
    pub shortcode: Option<String>,
    pub count: u32,
    #[dart(default = "false")]
    pub is_me: bool,
    /// Who reacted with this key: the current user first, then earliest
    /// first.
    #[dart(default = "const []")]
    pub senders: Vec<ChatMessageReactionSenderData>,
}

/// Someone who reacted to a message with a given key.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct ChatMessageReactionSenderData {
    pub user_id: String,
    /// Milliseconds since the Unix epoch; local time for a local echo.
    #[dart(reads_as = "DateTime")]
    pub timestamp: u64,
    #[dart(default = "false")]
    pub is_me: bool,
}

/// Another user's public read receipt on a message.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct ChatReadReceiptData {
    pub user_id: String,
    /// Milliseconds since the Unix epoch; the spec lets receipts omit it.
    #[dart(reads_as = "DateTime")]
    pub timestamp: Option<u64>,
}

/// The replied-to message of a reply, as far as it was fetched.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(tag = "status", rename_all = "camelCase")]
#[dart(external = "models/chat_message.dart")]
pub enum ChatReplyDetailsData {
    /// Not fetched yet; `timeline_fetch_reply_details` fetches it.
    Unavailable,
    Pending,
    /// The reply was carried over from a timeline that a rebuilt one
    /// replaced, which can fetch it only once it holds the reply itself.
    AwaitingTimeline,
    Ready {
        preview: Box<ThreadEventPreviewData>,
    },
    /// It could not be fetched, e.g. because it was deleted for good or the
    /// user may not see it.
    Error,
}

/// Reply count and latest reply shown under a thread root.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct ChatThreadSummaryData {
    #[dart(name = "replyCount")]
    pub num_replies: u32,
    /// `None` while the latest reply has not been loaded, e.g. when the
    /// homeserver only bundles the reply count.
    pub latest_reply: Option<ThreadEventPreviewData>,
}

/// One-line preview of a thread root or thread reply.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct ThreadEventPreviewData {
    pub event_id: Option<String>,
    pub sender_id: String,
    pub sender_name: String,
    pub sender_avatar_url: Option<String>,
    pub preview: MessagePreviewData,
    #[dart(name = "timestamp", reads_as = "DateTime")]
    pub timestamp_millis: i64,
}

#[derive(Clone, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(external = "models/room_thread.dart")]
pub struct RoomThreadData {
    pub root: ThreadEventPreviewData,
    pub num_replies: u32,
    pub latest_reply: Option<ThreadEventPreviewData>,
}

#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct RoomThreadsPageData {
    pub threads: Vec<RoomThreadData>,
    pub end_reached: bool,
}

#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct ForwardMessagesResultData {
    pub targets: Vec<ForwardTargetResultData>,
    /// Selected events that were no longer loaded or cannot be forwarded.
    #[dart(default = "const []")]
    pub skipped_event_ids: Vec<String>,
}

/// Outcome of forwarding messages into one target room.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ForwardTargetResultData {
    pub room_id: String,
    pub forwarded_count: u32,
    /// Set when not every message could be queued for this room.
    pub error: Option<String>,
    pub error_code: Option<ErrorCode>,
}

/// The room's pinned messages in `m.room.pinned_events` order (oldest pin
/// first), pushed through the `pinned_messages` event whenever it changes.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct PinnedMessagesData {
    pub room_id: String,
    pub can_pin: bool,
    /// Set until the pinned events have been fetched for the first time.
    #[dart(default = "false")]
    pub is_loading: bool,
    /// In `m.room.pinned_events` order, i.e. the oldest pin first.
    pub messages: Vec<PinnedMessageData>,
}

/// Who deleted a message, from its `redacted_because`.
#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(root)]
pub struct ChatRedactionData {
    /// `None` when the redaction event could not be loaded.
    pub redacted_by_id: Option<String>,
    /// The deleter's display name in the room, or their user id.
    pub redacted_by_name: Option<String>,
    #[dart(default = "false")]
    pub is_redacted_by_me: bool,
    pub reason: Option<String>,
}

/// `message` is `None` while the event is still being fetched, or for good
/// when it could not be fetched or was redacted.
#[derive(Clone, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct PinnedMessageData {
    pub event_id: String,
    pub message: Option<ChatMessageData>,
    #[dart(default = "false")]
    pub is_redacted: bool,
}

/// Result of `focused_timeline_open`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "FocusedTimelineOpening")]
pub struct FocusedTimelineData {
    /// Set when the event belongs to this thread, which a room's main view
    /// cannot show. Its focused timeline was then opened for that thread's
    /// view instead.
    pub thread_root_event_id: Option<String>,
}

#[cfg(any(test, feature = "testing"))]
pub fn test_chat_message(event_id: &str, body: &str) -> ChatMessageData {
    ChatMessageData {
        id: format!("id-{event_id}"),
        ..plain_chat_message(
            Some(event_id.to_owned()),
            "@alice:localhost".to_owned(),
            "Alice".to_owned(),
            body.to_owned(),
        )
    }
}

/// A text message with nothing else to it, to build other messages from.
pub fn plain_chat_message(
    event_id: Option<String>,
    sender_id: String,
    sender_name: String,
    body: String,
) -> ChatMessageData {
    ChatMessageData {
        id: String::new(),
        event_id,
        sender_id,
        sender_name,
        sender_avatar_url: None,
        body,
        formatted_body: None,
        document: None,
        emote_document: None,
        content: MessageContent::Text,
        shield: None,
        timestamp_millis: 0,
        is_me: false,
        can_delete: false,
        can_edit: false,
        can_forward: false,
        is_pinned: false,
        can_pin: true,
        can_react: false,
        is_edited: false,
        latest_edit_event_id: None,
        reactions: Vec::new(),
        read_receipts: Vec::new(),
        reply_to_event_id: None,
        reply_details: None,
        thread_summary: None,
        send_state: None,
        send_failure: None,
        failed_change: None,
        transaction_id: None,
        preview: MessagePreviewData::Message,
        is_highlighted: false,
        link_previews: None,
        content_kind: Some(MessageContentKind::Text),
    }
}
