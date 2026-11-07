//! The SDK's stored types as far as the importer reads them: what it wrote into
//! its state store, which only the importer still looks at. The names of types,
//! variants and fields are the format, and tests hold them to what the SDK
//! writes.

use ruma::{
    OwnedEventId, OwnedTransactionId,
    events::{
        AnyMessageLikeEventContent,
        room::{MediaSource, message::RoomMessageEventContent},
    },
    serde::Raw,
};
use serde::Deserialize;

#[derive(Deserialize)]
pub(super) struct ComposerDraft {
    pub(super) plain_text: String,
    pub(super) html_text: Option<String>,
    pub(super) draft_type: ComposerDraftType,
}

#[derive(Deserialize)]
pub(super) enum ComposerDraftType {
    NewMessage,
    Reply { event_id: OwnedEventId },
    Edit { event_id: OwnedEventId },
}

#[derive(Clone, Deserialize)]
pub(super) struct SerializableEventContent {
    event: Raw<AnyMessageLikeEventContent>,
    event_type: String,
}

impl SerializableEventContent {
    pub(super) fn raw(&self) -> (&Raw<AnyMessageLikeEventContent>, &str) {
        (&self.event, &self.event_type)
    }
}

/// Where a file is, of `MediaRequestParameters`.
#[derive(Clone, Deserialize)]
pub(super) struct MediaKey {
    pub(super) source: MediaSource,
}

#[derive(Clone, Deserialize)]
pub(super) enum QueuedRequestKind {
    Event {
        content: SerializableEventContent,
    },
    MediaUpload {
        content_type: String,
        cache_key: MediaKey,
    },
    Redaction {
        redacts: OwnedEventId,
        reason: Option<String>,
    },
}

#[derive(Deserialize)]
pub(super) enum QueueWedgeError {
    InsecureDevices {},
    IdentityViolations {},
    CrossVerificationRequired,
    MissingMediaContent,
    InvalidMimeType {},
    GenericApiError {},
}

#[derive(Deserialize)]
pub(super) enum DependentQueuedRequestKind {
    EditEvent {
        new_content: SerializableEventContent,
    },
    RedactEvent,
    RedactEventWithReason {},
    ReactEvent {
        key: String,
    },
    #[serde(alias = "UploadFileWithThumbnail")]
    UploadFileOrThumbnail {
        content_type: String,
        cache_key: MediaKey,
    },
    FinishUpload {
        local_echo: Box<RoomMessageEventContent>,
        file_upload: OwnedTransactionId,
        thumbnail_info: Option<FinishUploadThumbnailInfo>,
        #[serde(default)]
        extra_content: Option<serde_json::Map<String, serde_json::Value>>,
    },
}

#[derive(Deserialize)]
pub(super) struct FinishUploadThumbnailInfo {
    pub(super) txn: OwnedTransactionId,
}

#[derive(Deserialize)]
pub(super) struct SentMediaInfo {
    pub(super) file: MediaSource,
    pub(super) thumbnail: Option<MediaSource>,
}

#[derive(Deserialize)]
pub(super) enum SentRequestKey {
    Event { event_id: OwnedEventId },
    Media(SentMediaInfo),
    Redaction {},
}
