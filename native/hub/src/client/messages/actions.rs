//! Message, attachment, poll, edit, redaction, forwarding, and reaction actions.

use crate::client::rooms::lookup::{joined_room, known_room};
use crate::client::{
    media::streamed_upload::{STREAMING_THRESHOLD, start_streamed_upload},
    media::transfers::{
        QueuedUpload, UploadUpdates, cancel_transfer, retry_transfer, streamed_upload_id,
        track_upload,
    },
    media::{
        blurhash::compute_image_blurhash,
        outgoing_image::{
            EncodedImage, IMAGE_SIGNATURE_LENGTH, MAX_IMAGE_INPUT_BYTES, OutgoingImage,
            file_name_for, metadata_not_removable, preparation_slot, prepare_outgoing_image,
            starts_like_an_image,
        },
    },
    messages::html::plain_text_html,
    messages::reaction_shortcodes::{
        SHORTCODE_FIELD, is_image_reaction_key, remember_sent_shortcode, wire_shortcode,
    },
    messages::send_queue::resume_room_send_queue,
    messages::spoilers::{
        MSC4193_SPOILER_KEY, MSC4193_SPOILER_REASON_KEY, MediaSpoiler,
        forget_pending_media_spoiler_entry, media_spoiler_from_event_json,
        pending_media_spoiler_enqueued, remember_pending_media_spoiler,
    },
    session::lifecycle::{check_session, current_client, current_session, issuing_session},
    timeline::{TimelineTarget, ensure_timeline},
};
use crate::dto::{ForwardMessagesResultData, ForwardTargetResultData, PollEditOutcome};
use crate::error::{ErrorCode, HubError, HubResult, is_transient};
use matrix_sdk::{
    Client, Room,
    attachment::{
        AttachmentInfo, BaseAudioInfo, BaseFileInfo, BaseImageInfo, BaseVideoInfo, Thumbnail,
    },
    config::RequestConfig,
    room::{
        edit::EditedContent,
        reply::{EnforceThread, Reply},
    },
    ruma::{
        EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, TransactionId, UInt, UserId,
        events::{
            AnyMessageLikeEventContent, AnySyncMessageLikeEvent, AnySyncTimelineEvent, Mentions,
            MessageLikeEventType, SyncMessageLikeEvent,
            poll::{
                start::PollKind,
                unstable_end::UnstablePollEndEventContent,
                unstable_response::UnstablePollResponseEventContent,
                unstable_start::{
                    NewUnstablePollStartEventContent, UnstablePollAnswer, UnstablePollAnswers,
                    UnstablePollStartContentBlock,
                },
            },
            room::MediaSource,
            room::message::{
                AddMentions, FormattedBody, MessageType, ReplyWithinThread,
                RoomMessageEventContent, RoomMessageEventContentWithoutRelation,
                TextMessageEventContent,
            },
            sticker::StickerEventContent,
        },
        serde::Raw,
    },
};
use matrix_sdk_ui::timeline::{
    EventTimelineItem, Timeline, TimelineEventItemId, TimelineItemContent,
};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

/// A message the composer sends.
pub struct OutgoingText {
    pub body: String,
    pub formatted_body: Option<String>,
    pub mentions: Vec<String>,
    pub is_emote: bool,
}

#[cfg(test)]
impl OutgoingText {
    pub(crate) fn plain(body: impl Into<String>) -> Self {
        Self {
            body: body.into(),
            formatted_body: None,
            mentions: Vec::new(),
            is_emote: false,
        }
    }
}

pub async fn send_room_message(
    target: TimelineTarget<'_>,
    text: OutgoingText,
    reply_to_event_id: Option<String>,
) -> HubResult<()> {
    let reply_to_event_id = parse_optional_reply_to_event_id(reply_to_event_id)?;
    let room_timeline = ensure_timeline(target).await?;
    let content = build_message_content(text);
    let sent = match reply_to_event_id {
        Some(reply_to_event_id) => {
            let content: RoomMessageEventContentWithoutRelation = content.into();
            room_timeline
                .timeline
                .send_reply(content, reply_to_event_id)
                .await
        }
        None => room_timeline
            .timeline
            .send(content.into())
            .await
            .map(|_| ()),
    };
    sent.map_err(|error| HubError::sdk("Failed to send message", &error))
}

fn build_message_content(text: OutgoingText) -> RoomMessageEventContent {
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
    content.add_mentions(mentions_from_user_ids(&mentions))
}

/// Where an outgoing attachment's bytes come from. Media that already sits in
/// a file is read here rather than passed as a command payload, which Dart
/// would copy on the UI thread twice and keep alive until the send returned.
pub enum AttachmentBytes {
    File(PathBuf),
    Memory(Vec<u8>),
}

impl AttachmentBytes {
    /// Reads the attachment once it is known to be sendable, so that one the
    /// homeserver would refuse is never queued. A file is checked before it
    /// is read, so a huge one is not loaded into memory just to be refused.
    /// `expected_size` is the size the app showed for a picked file.
    async fn load(
        self,
        client: &Client,
        file_name: &str,
        expected_size: Option<u64>,
    ) -> HubResult<Vec<u8>> {
        let (opened, size) = self.open(file_name)?;
        ensure_sendable(client, size, expected_size).await?;
        opened.read(size, file_name).await
    }

    fn open(self, file_name: &str) -> HubResult<(OpenedAttachment, u64)> {
        match self {
            Self::Memory(bytes) => {
                let size = bytes.len() as u64;
                Ok((OpenedAttachment::Memory(bytes), size))
            }
            Self::File(path) => {
                let (file, size) = open_attachment_file(&path, file_name)?;
                Ok((OpenedAttachment::File(file), size))
            }
        }
    }
}

/// An attachment whose size is known and whose bytes all belong to that size,
/// even if the path it came from is replaced in the meantime.
enum OpenedAttachment {
    File(std::fs::File),
    Memory(Vec<u8>),
}

impl OpenedAttachment {
    async fn read(self, size: u64, file_name: &str) -> HubResult<Vec<u8>> {
        match self {
            Self::File(file) => read_attachment_file(file, size, file_name).await,
            Self::Memory(bytes) => Ok(bytes),
        }
    }

    /// Looks at the first bytes only, and leaves a file where it was.
    fn starts_like_an_image(&mut self, file_name: &str) -> HubResult<bool> {
        let file = match self {
            Self::File(file) => file,
            Self::Memory(bytes) => return Ok(starts_like_an_image(bytes)),
        };
        let read_error =
            |error: std::io::Error| HubError::sdk(&format!("Could not read {file_name}"), &error);
        let mut head = Vec::new();
        std::io::Read::read_to_end(
            &mut std::io::Read::take(&*file, IMAGE_SIGNATURE_LENGTH),
            &mut head,
        )
        .map_err(read_error)?;
        std::io::Seek::rewind(file).map_err(read_error)?;
        Ok(starts_like_an_image(&head))
    }
}

/// An image passes two limits. What this device can process comes first, from
/// the cheapest check to the dearest, and bounds what gets read into memory:
/// the size of the file, then its signature, then, in
/// [`prepare_outgoing_image`], its pixels and the memory they decode to. The
/// homeserver's limit comes last and goes by what is actually uploaded, since
/// a photo too large to send may well fit once compressed. Only what will go
/// out as it is gets held to that limit before it is read.
async fn load_outgoing_image(
    client: &Client,
    source: AttachmentBytes,
    file_name: &str,
    send_original: bool,
) -> HubResult<OutgoingImage> {
    let (mut opened, size) = source.open(file_name)?;
    if size == 0 {
        return Err(HubError::invalid("Cannot send an empty file"));
    }
    let can_process = size <= MAX_IMAGE_INPUT_BYTES && opened.starts_like_an_image(file_name)?;
    if send_original || !can_process {
        ensure_within_upload_limit(client, size).await?;
    }
    if !can_process && !send_original {
        return Err(metadata_not_removable());
    }

    let slot = preparation_slot().await;
    let bytes = opened.read(size, file_name).await?;
    let image = if can_process {
        let prepared = prepare_outgoing_image(bytes, send_original).await;
        if prepared.is_err() {
            // Offering to send the original makes no sense for one that cannot go.
            ensure_within_upload_limit(client, size).await?;
        }
        prepared?
    } else {
        OutgoingImage::untouched(bytes)
    };
    drop(slot);

    ensure_within_upload_limit(client, image.bytes.len() as u64).await?;
    if let Some(thumbnail) = &image.thumbnail {
        ensure_within_upload_limit(client, thumbnail.bytes.len() as u64).await?;
    }
    Ok(image)
}

async fn ensure_sendable(client: &Client, size: u64, expected_size: Option<u64>) -> HubResult<()> {
    if size == 0 {
        return Err(HubError::invalid("Cannot send an empty file"));
    }
    if expected_size.is_some_and(|expected| expected != size) {
        return Err(file_changed());
    }
    ensure_within_upload_limit(client, size).await
}

fn file_changed() -> HubError {
    HubError::invalid("The selected file changed before it could be sent")
}

/// Opens the file once so that the size checked against the upload limit and
/// the bytes read later belong to the same file, even if the path is replaced.
fn open_attachment_file(path: &Path, file_name: &str) -> HubResult<(std::fs::File, u64)> {
    let access_error =
        |error: std::io::Error| HubError::sdk(&format!("Could not access {file_name}"), &error);
    let file = std::fs::File::open(path).map_err(access_error)?;
    let metadata = file.metadata().map_err(access_error)?;
    if !metadata.is_file() {
        return Err(HubError::invalid("The selected attachment is not a file"));
    }
    Ok((file, metadata.len()))
}

/// Reads at most one byte past the checked size, so a file that grew after
/// the check is refused instead of being loaded whole.
async fn read_attachment_file(
    file: std::fs::File,
    size: u64,
    file_name: &str,
) -> HubResult<Vec<u8>> {
    let bytes = tokio::task::spawn_blocking(move || {
        let mut bytes = Vec::with_capacity(size as usize);
        std::io::Read::read_to_end(&mut std::io::Read::take(file, size + 1), &mut bytes)
            .map(|_| bytes)
    })
    .await
    .map_err(|error| HubError::sdk(&format!("Could not read {file_name}"), &error))?
    .map_err(|error| HubError::sdk(&format!("Could not read {file_name}"), &error))?;
    if bytes.len() as u64 != size {
        return Err(file_changed());
    }
    Ok(bytes)
}

pub struct ImageAttachment {
    pub file_name: String,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
    pub caption: Option<String>,
    /// Sends the file as it is instead of a compressed copy without metadata.
    pub send_original: bool,
}

pub async fn send_room_image(
    target: TimelineTarget<'_>,
    image: ImageAttachment,
    source: AttachmentBytes,
    reply_to_event_id: Option<String>,
) -> HubResult<()> {
    let relations = AttachmentRelations::parse(target, reply_to_event_id)?;
    let client = current_client().await?;
    let path = match &source {
        AttachmentBytes::File(path) => Some(path.clone()),
        AttachmentBytes::Memory(_) => None,
    };
    let OutgoingImage {
        bytes,
        differs_from_source,
        reencoded_as,
        dimensions,
        blurhash,
        is_animated,
        thumbnail,
    } = load_outgoing_image(&client, source, &image.file_name, image.send_original).await?;
    let retry_source = image_retry_source(path, differs_from_source, &bytes);
    let (width, height) = dimensions.unwrap_or((image.width, image.height));
    let image_info = BaseImageInfo {
        width: positive_uint(width),
        height: positive_uint(height),
        size: UInt::new(bytes.len() as u64),
        blurhash,
        is_animated,
    };
    let (file_name, mime_type) = match reencoded_as {
        Some(mime_type) => (file_name_for(&image.file_name, &mime_type), mime_type),
        None => (
            image.file_name,
            image.mime_type.parse().unwrap_or(mime::IMAGE_JPEG),
        ),
    };
    queue_attachment(
        target,
        QueuedAttachment {
            file_name,
            mime_type,
            bytes,
            info: AttachmentKind::Image(image_info, thumbnail.map(AttachmentThumbnail::from)),
            caption: image.caption,
            retry_source: Some(retry_source),
        },
        relations,
        "Failed to send image",
    )
    .await
}

/// A cleaned or compressed copy only exists in memory: a retry that read the
/// file again would send what the copy was made to keep back.
fn image_retry_source(
    path: Option<PathBuf>,
    differs_from_source: bool,
    bytes: &[u8],
) -> RetrySource {
    match path.filter(|_| !differs_from_source) {
        Some(path) => RetrySource::File {
            path,
            size: bytes.len() as u64,
        },
        None => RetrySource::Memory(Arc::new(bytes.to_vec())),
    }
}

struct QueuedAttachment {
    file_name: String,
    mime_type: mime::Mime,
    bytes: Vec<u8>,
    info: AttachmentKind,
    /// Sent as the event body, with the file name moved to `filename`.
    caption: Option<String>,
    retry_source: Option<RetrySource>,
}

/// The attachment infos Meteor sends, which unlike `AttachmentInfo` can be
/// kept to send an attachment again.
#[derive(Clone, Debug)]
pub(in crate::client) enum AttachmentKind {
    /// The thumbnail goes with it, so a resent attachment keeps its picture.
    Image(BaseImageInfo, Option<AttachmentThumbnail>),
    File(BaseFileInfo),
    Voice(BaseAudioInfo),
    Video(BaseVideoInfo, Option<AttachmentThumbnail>),
}

impl From<AttachmentKind> for AttachmentInfo {
    fn from(kind: AttachmentKind) -> Self {
        match kind {
            AttachmentKind::Image(info, _) => Self::Image(info),
            AttachmentKind::File(info) => Self::File(info),
            AttachmentKind::Voice(info) => Self::Voice(info),
            AttachmentKind::Video(info, _) => Self::Video(info),
        }
    }
}

impl AttachmentKind {
    fn thumbnail(&self) -> Option<Thumbnail> {
        let (Self::Image(_, Some(thumbnail)) | Self::Video(_, Some(thumbnail))) = self else {
            return None;
        };
        Some(Thumbnail {
            data: thumbnail.data.as_ref().clone(),
            content_type: thumbnail.content_type.clone(),
            height: UInt::from(thumbnail.height),
            width: UInt::from(thumbnail.width),
            size: UInt::new(thumbnail.data.len() as u64).unwrap_or_default(),
        })
    }
}

/// An image's thumbnail or a video's still frame, which unlike [`Thumbnail`]
/// can be kept to send the attachment again.
#[derive(Clone, Debug)]
pub(in crate::client) struct AttachmentThumbnail {
    data: Arc<Vec<u8>>,
    content_type: mime::Mime,
    width: u32,
    height: u32,
}

impl From<EncodedImage> for AttachmentThumbnail {
    fn from(image: EncodedImage) -> Self {
        Self {
            data: Arc::new(image.bytes),
            content_type: image.mime_type,
            width: image.width,
            height: image.height,
        }
    }
}

#[derive(Clone, Debug)]
pub(in crate::client) enum RetrySource {
    /// Read again, and refused if its size changed in the meantime.
    File {
        path: PathBuf,
        size: u64,
    },
    Memory(Arc<Vec<u8>>),
}

/// Everything needed to queue a cancelled attachment again, as it was first
/// sent: same file, caption and place in a thread or reply chain.
#[derive(Clone, Debug)]
pub(in crate::client) struct UploadRecipe {
    file_name: String,
    mime_type: mime::Mime,
    info: AttachmentKind,
    caption: Option<String>,
    thread_root: Option<OwnedEventId>,
    in_reply_to: Option<OwnedEventId>,
    latest_event_id: Option<OwnedEventId>,
    source: RetrySource,
}

impl UploadRecipe {
    pub(in crate::client) fn file_name(&self) -> &str {
        &self.file_name
    }

    pub(in crate::client) fn mime_type(&self) -> &mime::Mime {
        &self.mime_type
    }

    pub(in crate::client) fn caption(&self) -> Option<&str> {
        self.caption.as_deref()
    }

    pub(in crate::client) fn thread_root(&self) -> Option<&EventId> {
        self.thread_root.as_deref()
    }

    pub(in crate::client) fn in_reply_to(&self) -> Option<&EventId> {
        self.in_reply_to.as_deref()
    }

    pub(in crate::client) fn video_info(&self) -> Option<&BaseVideoInfo> {
        match &self.info {
            AttachmentKind::Video(info, _) => Some(info),
            _ => None,
        }
    }

    /// What keeping this recipe keeps in memory, if anything worth counting.
    pub(in crate::client) fn memory_size(&self) -> Option<u64> {
        match &self.source {
            RetrySource::Memory(bytes) => Some(bytes.len() as u64),
            RetrySource::File { .. } => None,
        }
    }
}

/// Parsed before any other work, so invalid ids fail fast instead of after
/// reading a file or opening the timeline.
struct AttachmentRelations {
    thread_root: Option<OwnedEventId>,
    in_reply_to: Option<OwnedEventId>,
}

impl AttachmentRelations {
    fn parse(target: TimelineTarget<'_>, reply_to_event_id: Option<String>) -> HubResult<Self> {
        let in_reply_to = parse_optional_reply_to_event_id(reply_to_event_id)?;
        let thread_root = target
            .thread_root_event_id
            .map(EventId::parse)
            .transpose()
            .map_err(|error| HubError::sdk("Invalid thread root event id", &error))?;
        Ok(Self {
            thread_root,
            in_reply_to,
        })
    }
}

/// Goes through the room's send queue rather than `Timeline::send_attachment`
/// so the call returns once the media is stored locally, upload and network
/// failures show up on the local echo where they can be retried, and
/// enqueueing failures keep their `RoomSendQueueError` type, which the
/// timeline would collapse into `FailedSendingAttachment`.
async fn queue_attachment(
    target: TimelineTarget<'_>,
    attachment: QueuedAttachment,
    AttachmentRelations {
        thread_root,
        in_reply_to,
    }: AttachmentRelations,
    failure_context: &str,
) -> HubResult<()> {
    let room_timeline = ensure_timeline(target).await?;
    let timeline = &room_timeline.timeline;
    let latest_event_id = match (&thread_root, &in_reply_to) {
        (Some(_), None) => timeline.latest_event_id().await,
        _ => None,
    };
    let (recipe, bytes) = attachment.into_recipe(thread_root, in_reply_to, latest_event_id);
    send_tracked_attachment(timeline.room(), recipe, bytes, failure_context)
        .await
        .map(|_| ())
}

impl QueuedAttachment {
    fn into_recipe(
        self,
        thread_root: Option<OwnedEventId>,
        in_reply_to: Option<OwnedEventId>,
        latest_event_id: Option<OwnedEventId>,
    ) -> (UploadRecipe, Vec<u8>) {
        let Self {
            file_name,
            mime_type,
            bytes,
            info,
            caption,
            retry_source,
        } = self;
        let recipe = UploadRecipe {
            file_name,
            mime_type,
            info,
            caption,
            thread_root,
            in_reply_to,
            latest_event_id,
            source: retry_source.unwrap_or_else(|| RetrySource::Memory(Arc::new(bytes.clone()))),
        };
        (recipe, bytes)
    }
}

/// Queues the attachment and follows its upload; returns the transfer id.
async fn send_tracked_attachment(
    room: &Room,
    recipe: UploadRecipe,
    bytes: Vec<u8>,
    failure_context: &str,
) -> HubResult<Option<String>> {
    let client = room.client();
    let is_encrypted = room
        .latest_encryption_state()
        .await
        .is_ok_and(|state| state.is_encrypted());
    // Without them the message still goes out, only without its progress.
    let updates = UploadUpdates::subscribe(&client, room).await.ok();
    let size = bytes.len() as u64;
    let transaction_id = TransactionId::new();
    let config = matrix_sdk::attachment::AttachmentConfig {
        txn_id: Some(transaction_id.clone()),
        info: Some(recipe.info.clone().into()),
        thumbnail: recipe.info.thumbnail(),
        caption: recipe.caption.clone().map(TextMessageEventContent::plain),
        reply: attachment_reply(
            recipe.thread_root.clone(),
            recipe.in_reply_to.clone(),
            recipe.latest_event_id.clone(),
        ),
        mentions: Some(Mentions::new()),
    };
    let handle = room
        .send_queue()
        .send_attachment(
            recipe.file_name.clone(),
            recipe.mime_type.clone(),
            bytes,
            config,
        )
        .await
        .map_err(|error| HubError::sdk(failure_context, &error))?;
    let Some(updates) = updates else {
        return Ok(None);
    };
    let file_name = recipe.file_name.clone();
    let upload = QueuedUpload {
        handle,
        transaction_id,
        file_name,
        size,
        is_encrypted,
        recipe: Some(recipe),
    };
    Ok(track_upload(room, upload, updates).ok())
}

/// Sends `bytes` as a PNG the way a pasted screenshot goes out, returning
/// the id of its upload transfer.
#[cfg(test)]
pub(in crate::client) async fn send_test_image(
    room: &Room,
    bytes: Vec<u8>,
) -> HubResult<Option<String>> {
    let bytes = AttachmentBytes::Memory(bytes)
        .load(&room.client(), "pasted.png", None)
        .await?;
    let recipe = UploadRecipe {
        file_name: "pasted.png".to_owned(),
        mime_type: mime::IMAGE_PNG,
        info: AttachmentKind::Image(BaseImageInfo::default(), None),
        caption: None,
        thread_root: None,
        in_reply_to: None,
        latest_event_id: None,
        source: RetrySource::Memory(Arc::new(bytes.clone())),
    };
    send_tracked_attachment(room, recipe, bytes, "Failed to send image").await
}

/// Sends `bytes` through everything a picked photo goes through, returning
/// the id of its upload transfer.
#[cfg(test)]
pub(in crate::client) async fn send_test_photo(
    room: &Room,
    bytes: Vec<u8>,
) -> HubResult<Option<String>> {
    let image = load_outgoing_image(
        &room.client(),
        AttachmentBytes::Memory(bytes),
        "photo.bmp",
        false,
    )
    .await?;
    let recipe = UploadRecipe {
        file_name: "photo.jpg".to_owned(),
        mime_type: mime::IMAGE_JPEG,
        info: AttachmentKind::Image(BaseImageInfo::default(), None),
        caption: None,
        thread_root: None,
        in_reply_to: None,
        latest_event_id: None,
        source: RetrySource::Memory(Arc::new(image.bytes.clone())),
    };
    send_tracked_attachment(room, recipe, image.bytes, "Failed to send image").await
}

/// Sends the recording at `path` the way the app sends a voice message,
/// returning the id of its upload transfer.
#[cfg(test)]
pub(in crate::client) async fn send_test_voice(
    room: &Room,
    path: PathBuf,
) -> HubResult<Option<String>> {
    let bytes = AttachmentBytes::File(path)
        .load(&room.client(), "voice.ogg", None)
        .await?;
    let (recipe, bytes) = voice_attachment("voice.ogg".to_owned(), "audio/ogg", bytes, 1500)
        .into_recipe(None, None, None);
    send_tracked_attachment(room, recipe, bytes, "Failed to send voice message").await
}

/// Sends the file at `path` the way the app sends a large file, returning
/// the id of its upload transfer.
#[cfg(test)]
pub(in crate::client) async fn send_test_large_file(
    room: &Room,
    path: PathBuf,
    size: u64,
) -> HubResult<String> {
    let info = AttachmentKind::File(BaseFileInfo {
        size: UInt::new(size),
    });
    send_test_large_attachment(room, path, size, info).await
}

/// Streams the file at `path` as a video with a still frame.
#[cfg(test)]
pub(in crate::client) async fn send_test_large_video(
    room: &Room,
    path: PathBuf,
    size: u64,
) -> HubResult<String> {
    let thumbnail = AttachmentThumbnail {
        data: Arc::new(vec![1, 2, 3]),
        content_type: mime::IMAGE_JPEG,
        width: 4,
        height: 3,
    };
    let info = AttachmentKind::Video(
        BaseVideoInfo {
            size: UInt::new(size),
            ..BaseVideoInfo::default()
        },
        Some(thumbnail),
    );
    send_test_large_attachment(room, path, size, info).await
}

#[cfg(test)]
async fn send_test_large_attachment(
    room: &Room,
    path: PathBuf,
    size: u64,
    info: AttachmentKind,
) -> HubResult<String> {
    let recipe = UploadRecipe {
        file_name: "large.bin".to_owned(),
        mime_type: mime::APPLICATION_OCTET_STREAM,
        info,
        caption: None,
        thread_root: None,
        in_reply_to: None,
        latest_event_id: None,
        source: RetrySource::File {
            path: path.clone(),
            size,
        },
    };
    start_streamed_upload(room, recipe, &path, size).await
}

/// Sends a cancelled attachment again as a new message.
pub(in crate::client) async fn requeue_upload(
    room: &Room,
    recipe: UploadRecipe,
) -> HubResult<Option<String>> {
    let bytes = match &recipe.source {
        RetrySource::File { path, size } if *size >= STREAMING_THRESHOLD => {
            let (path, size) = (path.clone(), *size);
            let (_, found_size) = open_attachment_file(&path, &recipe.file_name)?;
            ensure_sendable(&room.client(), found_size, Some(size)).await?;
            return start_streamed_upload(room, recipe, &path, size)
                .await
                .map(Some);
        }
        RetrySource::File { path, size } => {
            AttachmentBytes::File(path.clone())
                .load(&room.client(), &recipe.file_name, Some(*size))
                .await?
        }
        RetrySource::Memory(bytes) => bytes.as_ref().clone(),
    };
    send_tracked_attachment(room, recipe, bytes, "Failed to send the attachment again").await
}

/// An attachment that is sent from its file on disk.
struct AttachmentFile {
    file_name: String,
    mime_type: mime::Mime,
    path: PathBuf,
    size: u64,
    info: AttachmentKind,
    caption: Option<String>,
}

/// Queues a small file like any attachment. A large one is streamed from disk
/// instead, see [`start_streamed_upload`].
async fn send_attachment_file(
    target: TimelineTarget<'_>,
    client: &Client,
    attachment: AttachmentFile,
    relations: AttachmentRelations,
    failure_context: &str,
) -> HubResult<()> {
    let AttachmentFile {
        file_name,
        mime_type,
        path,
        size,
        info,
        caption,
    } = attachment;
    let retry_source = RetrySource::File {
        path: path.clone(),
        size,
    };
    if size < STREAMING_THRESHOLD {
        let bytes = AttachmentBytes::File(path)
            .load(client, &file_name, Some(size))
            .await?;
        return queue_attachment(
            target,
            QueuedAttachment {
                file_name,
                mime_type,
                bytes,
                info,
                caption,
                retry_source: Some(retry_source),
            },
            relations,
            failure_context,
        )
        .await;
    }
    let (_, found_size) = open_attachment_file(&path, &file_name)?;
    ensure_sendable(client, found_size, Some(size)).await?;
    let room_timeline = ensure_timeline(target).await?;
    let timeline = &room_timeline.timeline;
    let AttachmentRelations {
        thread_root,
        in_reply_to,
    } = relations;
    let latest_event_id = match (&thread_root, &in_reply_to) {
        (Some(_), None) => timeline.latest_event_id().await,
        _ => None,
    };
    let recipe = UploadRecipe {
        file_name,
        mime_type,
        info,
        caption,
        thread_root,
        in_reply_to,
        latest_event_id,
        source: retry_source,
    };
    start_streamed_upload(timeline.room(), recipe, &path, size)
        .await
        .map(|_| ())
}

/// What the SDK allows any small upload: this one shares the uplink with
/// other large files.
const STREAMED_THUMBNAIL_TIMEOUT: Duration = Duration::from_secs(5 * 60);

/// Uploads the still frame of a streamed video, if it has one. Tries as
/// briefly as the send queue does before it reports a failure, since left to
/// itself the SDK keeps quiet about a failing server for a quarter of an hour.
pub(in crate::client) async fn upload_streamed_thumbnail(
    client: &Client,
    is_encrypted: bool,
    recipe: &UploadRecipe,
) -> Result<Option<UploadedThumbnail>, MediaUploadError> {
    let AttachmentKind::Video(_, Some(thumbnail)) = &recipe.info else {
        return Ok(None);
    };
    let image = EncodedImage {
        bytes: thumbnail.data.as_ref().clone(),
        mime_type: thumbnail.content_type.clone(),
        width: thumbnail.width,
        height: thumbnail.height,
    };
    let request_config = RequestConfig::short_retry().timeout(STREAMED_THUMBNAIL_TIMEOUT);
    UploadedThumbnail::upload(client, is_encrypted, image, Some(request_config))
        .await
        .map(Some)
}

/// The message of a streamed attachment, as the send queue would have built
/// it: its `make_media_event` is private to the SDK.
pub(in crate::client) fn streamed_message_content(
    recipe: &UploadRecipe,
    media: MediaSource,
    thumbnail: Option<UploadedThumbnail>,
) -> HubResult<Raw<AnyMessageLikeEventContent>> {
    let mut info = serde_json::Map::new();
    info.insert("mimetype".into(), recipe.mime_type.essence_str().into());
    let msgtype = match &recipe.info {
        AttachmentKind::Video(video, _) => {
            if let Some(size) = video.size {
                info.insert("size".into(), u64::from(size).into());
            }
            if let Some(width) = video.width {
                info.insert("w".into(), u64::from(width).into());
            }
            if let Some(height) = video.height {
                info.insert("h".into(), u64::from(height).into());
            }
            if let Some(duration) = video.duration {
                info.insert("duration".into(), (duration.as_millis() as u64).into());
            }
            if let Some(blurhash) = &video.blurhash {
                info.insert("xyz.amorgan.blurhash".into(), blurhash.clone().into());
            }
            "m.video"
        }
        AttachmentKind::File(file) => {
            if let Some(size) = file.size {
                info.insert("size".into(), u64::from(size).into());
            }
            "m.file"
        }
        AttachmentKind::Image(..) | AttachmentKind::Voice(_) => {
            return Err(HubError::invalid("Only videos and files are streamed"));
        }
    };
    if let Some(thumbnail) = thumbnail {
        info.insert(thumbnail.key.into(), thumbnail.value);
        info.insert("thumbnail_info".into(), thumbnail.info);
    }
    let mut content = serde_json::json!({
        "msgtype": msgtype,
        "body": recipe.caption.as_deref().unwrap_or(&recipe.file_name),
        "filename": recipe.file_name,
        "info": info,
        "m.mentions": {},
    });
    match media {
        MediaSource::Plain(uri) => content["url"] = uri.to_string().into(),
        MediaSource::Encrypted(file) => {
            content["file"] = serde_json::to_value(&file)
                .map_err(|error| HubError::sdk("Failed to describe the upload", &error))?;
        }
    }
    let in_reply_to = recipe.in_reply_to.as_ref().map(|id| id.as_str());
    let relates_to = match &recipe.thread_root {
        Some(root) => Some(thread_relation(
            root.as_str(),
            in_reply_to,
            recipe.latest_event_id.as_ref().map(|id| id.as_str()),
        )),
        None => in_reply_to.map(reply_relation),
    };
    if let Some(relates_to) = relates_to {
        content["m.relates_to"] = relates_to;
    }
    serde_json::value::to_raw_value(&content)
        .map(Raw::from_json)
        .map_err(|error| HubError::sdk("Failed to build the message", &error))
}

/// What `Timeline::send_attachment` infers from the timeline focus: a reply
/// in a thread stays in the thread, and without one a thread timeline still
/// sends into the thread, with a reply fallback to its latest event (or the
/// root when none is known) for clients without thread support.
fn attachment_reply(
    thread_root: Option<OwnedEventId>,
    in_reply_to: Option<OwnedEventId>,
    latest_event_id: Option<OwnedEventId>,
) -> Option<Reply> {
    let (event_id, enforce_thread) = match (thread_root, in_reply_to) {
        (Some(_), Some(in_reply_to)) => {
            (in_reply_to, EnforceThread::Threaded(ReplyWithinThread::Yes))
        }
        (None, Some(in_reply_to)) => (in_reply_to, EnforceThread::MaybeThreaded),
        (Some(thread_root), None) => (
            latest_event_id.unwrap_or(thread_root),
            EnforceThread::Threaded(ReplyWithinThread::No),
        ),
        (None, None) => return None,
    };
    Some(Reply {
        event_id,
        enforce_thread,
        add_mentions: AddMentions::Yes,
    })
}

pub struct SpoilerImage {
    pub file_name: String,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
    pub caption: Option<String>,
    pub spoiler: MediaSpoiler,
    /// Sends the file as it is instead of a compressed copy without metadata.
    pub send_original: bool,
}

/// `AttachmentConfig` cannot carry the MSC4193 keys and the send queue stores
/// media events as typed ruma content, which drops unknown keys. So the image
/// is uploaded (encrypted in encrypted rooms) up front and the event goes
/// through the send queue as raw JSON. The timeline still shows a local echo,
/// but only once the upload has finished, and an interrupted upload is not
/// retried by the queue.
pub async fn send_room_spoiler_image(
    target: TimelineTarget<'_>,
    image: SpoilerImage,
    source: AttachmentBytes,
    reply_to_event_id: Option<String>,
) -> HubResult<()> {
    let client = current_client().await?;
    let session = issuing_session().unwrap_or_else(current_session);
    let room_timeline = ensure_timeline(target).await?;
    let room = room_timeline.timeline.room();
    // The blurhash stays out: it would show the image through the spoiler.
    let OutgoingImage {
        bytes,
        reencoded_as,
        dimensions,
        thumbnail,
        ..
    } = load_outgoing_image(&client, source, &image.file_name, image.send_original).await?;
    let (width, height) = dimensions.unwrap_or((image.width, image.height));
    let (file_name, mime_type) = match reencoded_as {
        Some(mime_type) => (file_name_for(&image.file_name, &mime_type), mime_type),
        None => (
            image.file_name.clone(),
            image.mime_type.parse().unwrap_or(mime::IMAGE_JPEG),
        ),
    };
    let image = SpoilerImage {
        file_name,
        width,
        height,
        ..image
    };
    let is_encrypted = room
        .latest_encryption_state()
        .await
        .map_err(|error| HubError::sdk("Could not read the room encryption state", &error))?
        .is_encrypted();
    let size = bytes.len();
    let (media_value, media_uri) =
        upload_media(&client, is_encrypted, &mime_type, bytes, None).await?;
    let media_key = if is_encrypted { "file" } else { "url" };
    let thumbnail = match thumbnail {
        Some(thumbnail) => {
            Some(UploadedThumbnail::upload(&client, is_encrypted, thumbnail, None).await?)
        }
        None => None,
    };

    let relates_to = match target.thread_root_event_id {
        Some(thread_root_event_id) => {
            let latest_event_id = room_timeline
                .timeline
                .latest_event_id()
                .await
                .map(|event_id| event_id.to_string());
            Some(thread_relation(
                thread_root_event_id,
                reply_to_event_id.as_deref(),
                latest_event_id.as_deref(),
            ))
        }
        None => reply_to_event_id.as_deref().map(reply_relation),
    };
    let content = spoiler_image_content(
        &image,
        mime_type.essence_str(),
        size,
        media_key,
        media_value,
        thumbnail,
        relates_to,
    );
    let raw = serde_json::value::to_raw_value(&content)
        .map(Raw::from_json)
        .map_err(|error| HubError::sdk("Failed to build the message", &error))?;
    let spoiler = remember_pending_media_spoiler(
        session,
        room.room_id().to_owned(),
        media_uri.clone(),
        image.spoiler,
    )?;
    // Logout cleared the spoilers if it ended the session since, and the
    // image must not be queued unmasked.
    if let Err(error) = check_session(Some(session)) {
        forget_pending_media_spoiler_entry(&media_uri, spoiler);
        return Err(error);
    }
    match room
        .send_queue()
        .send_raw(raw, "m.room.message".to_owned())
        .await
    {
        Ok(_) => {
            pending_media_spoiler_enqueued(&media_uri, spoiler);
            Ok(())
        }
        Err(error) => {
            forget_pending_media_spoiler_entry(&media_uri, spoiler);
            Err(HubError::sdk("Failed to send image", &error))
        }
    }
}

/// Uploads media the send queue does not handle, encrypting it in an encrypted
/// room. Returns what the event refers to it by, and its URI.
/// A small upload that failed, and whether sending it again can help.
pub(in crate::client) struct MediaUploadError {
    pub(in crate::client) error: HubError,
    pub(in crate::client) is_transient: bool,
}

impl MediaUploadError {
    fn of_request(error: &matrix_sdk::Error) -> Self {
        Self {
            error: HubError::sdk("Upload failed", error),
            is_transient: is_transient(error),
        }
    }
}

impl From<MediaUploadError> for HubError {
    fn from(failure: MediaUploadError) -> Self {
        failure.error
    }
}

async fn upload_media(
    client: &Client,
    is_encrypted: bool,
    mime_type: &mime::Mime,
    bytes: Vec<u8>,
    request_config: Option<RequestConfig>,
) -> Result<(serde_json::Value, String), MediaUploadError> {
    if is_encrypted {
        let mut reader = std::io::Cursor::new(bytes);
        let upload = client.upload_encrypted_file(&mut reader);
        let upload = match request_config {
            Some(request_config) => upload.with_request_config(request_config),
            None => upload,
        };
        let file = upload
            .await
            .map_err(|error| MediaUploadError::of_request(&error))?;
        let uri = file.url.to_string();
        let value = serde_json::to_value(&file).map_err(|error| MediaUploadError {
            error: HubError::sdk("Failed to describe the upload", &error),
            is_transient: false,
        })?;
        Ok((value, uri))
    } else {
        let response = client
            .media()
            .upload(mime_type, bytes, request_config)
            .await
            .map_err(|error| MediaUploadError::of_request(&error))?;
        let uri = response.content_uri.to_string();
        Ok((serde_json::Value::String(uri.clone()), uri))
    }
}

/// The `info` fields of a thumbnail uploaded for a raw event.
pub(in crate::client) struct UploadedThumbnail {
    key: &'static str,
    value: serde_json::Value,
    info: serde_json::Value,
}

impl UploadedThumbnail {
    async fn upload(
        client: &Client,
        is_encrypted: bool,
        thumbnail: EncodedImage,
        request_config: Option<RequestConfig>,
    ) -> Result<Self, MediaUploadError> {
        let EncodedImage {
            bytes,
            mime_type,
            width,
            height,
        } = thumbnail;
        let info = serde_json::json!({
            "mimetype": mime_type.essence_str(),
            "size": bytes.len(),
            "w": width,
            "h": height,
        });
        let (value, _) =
            upload_media(client, is_encrypted, &mime_type, bytes, request_config).await?;
        let key = if is_encrypted {
            "thumbnail_file"
        } else {
            "thumbnail_url"
        };
        Ok(Self { key, value, info })
    }
}

fn spoiler_image_content(
    image: &SpoilerImage,
    mime_type: &str,
    size: usize,
    media_key: &str,
    media_value: serde_json::Value,
    thumbnail: Option<UploadedThumbnail>,
    relates_to: Option<serde_json::Value>,
) -> serde_json::Value {
    let mut info = serde_json::Map::new();
    info.insert("mimetype".into(), mime_type.into());
    info.insert("size".into(), size.into());
    if image.width > 0 && image.height > 0 {
        info.insert("w".into(), image.width.into());
        info.insert("h".into(), image.height.into());
    }
    if let Some(thumbnail) = thumbnail {
        info.insert(thumbnail.key.into(), thumbnail.value);
        info.insert("thumbnail_info".into(), thumbnail.info);
    }
    let mut content = serde_json::json!({
        "msgtype": "m.image",
        "body": image.caption.as_deref().unwrap_or(&image.file_name),
        "filename": image.file_name,
        "info": info,
        "m.mentions": {},
        MSC4193_SPOILER_KEY: true,
    });
    content[media_key] = media_value;
    if let Some(reason) = image.spoiler.reason.as_deref() {
        content[MSC4193_SPOILER_REASON_KEY] = reason.into();
    }
    if let Some(relates_to) = relates_to {
        content["m.relates_to"] = relates_to;
    }
    content
}

fn reply_relation(reply_to_event_id: &str) -> serde_json::Value {
    serde_json::json!({
        "m.in_reply_to": { "event_id": reply_to_event_id },
    })
}

/// The relation `Timeline::send` would add in a thread timeline: an explicit
/// in-thread reply, or otherwise a reply fallback to the thread's latest event
/// for clients without thread support.
fn thread_relation(
    thread_root_event_id: &str,
    reply_to_event_id: Option<&str>,
    latest_event_id: Option<&str>,
) -> serde_json::Value {
    let in_reply_to = reply_to_event_id
        .or(latest_event_id)
        .unwrap_or(thread_root_event_id);
    serde_json::json!({
        "rel_type": "m.thread",
        "event_id": thread_root_event_id,
        "is_falling_back": reply_to_event_id.is_none(),
        "m.in_reply_to": { "event_id": in_reply_to },
    })
}

pub async fn send_room_file(
    target: TimelineTarget<'_>,
    file_name: String,
    mime_type: String,
    source_path: String,
    expected_file_size: u64,
    caption: Option<String>,
    reply_to_event_id: Option<String>,
) -> HubResult<()> {
    let relations = AttachmentRelations::parse(target, reply_to_event_id)?;
    let client = current_client().await?;
    send_attachment_file(
        target,
        &client,
        AttachmentFile {
            file_name,
            mime_type: mime_type.parse().unwrap_or(mime::APPLICATION_OCTET_STREAM),
            path: PathBuf::from(source_path),
            size: expected_file_size,
            info: AttachmentKind::File(BaseFileInfo {
                size: UInt::new(expected_file_size),
            }),
            caption,
        },
        relations,
        "Failed to send file",
    )
    .await
}

pub struct VideoAttachment {
    pub file_name: String,
    pub mime_type: String,
    pub source_path: String,
    pub file_size: u64,
    pub width: u32,
    pub height: u32,
    pub duration_millis: Option<u64>,
    /// A JPEG or PNG still frame the platform took from the video.
    pub thumbnail: Option<VideoThumbnailFile>,
    pub caption: Option<String>,
}

pub struct VideoThumbnailFile {
    pub path: String,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
}

/// Sends a video with what the platform could read of it. A still frame
/// that cannot be read leaves the video without one rather than unsent.
pub async fn send_room_video(
    target: TimelineTarget<'_>,
    video: VideoAttachment,
    reply_to_event_id: Option<String>,
) -> HubResult<()> {
    let relations = AttachmentRelations::parse(target, reply_to_event_id)?;
    let client = current_client().await?;
    let (thumbnail, blurhash) = match video.thumbnail {
        Some(file) => match tokio::fs::read(&file.path).await {
            Ok(data) if !data.is_empty() => {
                let (data, blurhash) = compute_image_blurhash(data).await;
                let thumbnail = AttachmentThumbnail {
                    data: Arc::new(data),
                    content_type: file.mime_type.parse().unwrap_or(mime::IMAGE_JPEG),
                    width: file.width,
                    height: file.height,
                };
                (Some(thumbnail), blurhash)
            }
            _ => (None, None),
        },
        None => (None, None),
    };
    let info = BaseVideoInfo {
        duration: video.duration_millis.map(Duration::from_millis),
        height: positive_uint(video.height),
        width: positive_uint(video.width),
        size: UInt::new(video.file_size),
        blurhash,
    };
    send_attachment_file(
        target,
        &client,
        AttachmentFile {
            file_name: video.file_name,
            mime_type: video
                .mime_type
                .parse()
                .unwrap_or(mime::APPLICATION_OCTET_STREAM),
            path: PathBuf::from(video.source_path),
            size: video.file_size,
            info: AttachmentKind::Video(info, thumbnail),
            caption: video.caption,
        },
        relations,
        "Failed to send video",
    )
    .await
}

/// A limit that cannot be fetched (e.g. offline) is no reason to refuse:
/// the send queue checks it again before uploading.
async fn ensure_within_upload_limit(client: &Client, file_size: u64) -> HubResult<()> {
    if let Ok(max_upload_size) = client.load_or_fetch_max_upload_size().await
        && file_size > u64::from(max_upload_size)
    {
        return Err(HubError::new(
            ErrorCode::TooLarge,
            format!(
                "File exceeds the homeserver upload limit ({})",
                format_file_size(u64::from(max_upload_size))
            ),
        ));
    }
    Ok(())
}

fn format_file_size(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut value = bytes as f64;
    let mut unit = 0;
    while value >= 1024.0 && unit < UNITS.len() - 1 {
        value /= 1024.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{} {}", bytes, UNITS[unit])
    } else {
        format!("{value:.1} {}", UNITS[unit])
    }
}

pub async fn send_room_audio(
    target: TimelineTarget<'_>,
    file_name: String,
    mime_type: String,
    source_path: String,
    duration_millis: u32,
    reply_to_event_id: Option<String>,
) -> HubResult<()> {
    let relations = AttachmentRelations::parse(target, reply_to_event_id)?;
    let client = current_client().await?;
    let bytes = AttachmentBytes::File(PathBuf::from(source_path))
        .load(&client, &file_name, None)
        .await?;
    queue_attachment(
        target,
        voice_attachment(file_name, &mime_type, bytes, duration_millis),
        relations,
        "Failed to send voice message",
    )
    .await
}

/// The recording is a temporary file that the app deletes once the message
/// is queued, so a retry sends the bytes kept here instead.
fn voice_attachment(
    file_name: String,
    mime_type: &str,
    bytes: Vec<u8>,
    duration_millis: u32,
) -> QueuedAttachment {
    let audio_info = BaseAudioInfo {
        duration: Some(Duration::from_millis(duration_millis as u64)),
        size: UInt::new(bytes.len() as u64),
        waveform: None,
    };
    QueuedAttachment {
        file_name,
        mime_type: mime_type.parse().unwrap_or(mime::APPLICATION_OCTET_STREAM),
        info: AttachmentKind::Voice(audio_info),
        caption: None,
        retry_source: Some(RetrySource::Memory(Arc::new(bytes.clone()))),
        bytes,
    }
}

fn parse_optional_reply_to_event_id(
    reply_to_event_id: Option<String>,
) -> HubResult<Option<OwnedEventId>> {
    reply_to_event_id
        .map(EventId::parse)
        .transpose()
        .map_err(|error| HubError::sdk("Invalid reply event id", &error))
}

pub async fn edit_room_message(
    target: TimelineTarget<'_>,
    event_id: &str,
    body: String,
    formatted_body: Option<String>,
    mentions: Vec<String>,
) -> HubResult<()> {
    let room_timeline = ensure_timeline(target).await?;

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?;
    let Some(item) = room_timeline.timeline.item_by_event_id(&event_id).await else {
        return edit_event_outside_timeline(
            &room_timeline.timeline,
            &event_id,
            body,
            formatted_body,
            &mentions,
        )
        .await;
    };
    let msgtype = item
        .content()
        .as_message()
        .map(|message| message.msgtype())
        .ok_or_else(|| HubError::invalid("Only messages can be edited"))?;
    let edited_content =
        edited_content_for_message_type(msgtype, body.trim(), formatted_body, &mentions)?;

    room_timeline
        .timeline
        .edit(&item.identifier(), edited_content)
        .await
        .map_err(|error| HubError::sdk("Failed to edit message", &error))
}

/// Edits a message the timeline has not loaded, such as the target of an edit
/// draft restored after a restart, by fetching it from the event cache or the
/// homeserver. The edit still goes through the send queue.
async fn edit_event_outside_timeline(
    timeline: &Timeline,
    event_id: &EventId,
    body: String,
    formatted_body: Option<String>,
    mentions: &[String],
) -> HubResult<()> {
    let room = timeline.room();
    let event = room
        .load_or_fetch_event(event_id, None)
        .await
        .map_err(|error| HubError::sdk("Failed to load the message to edit", &error))?;
    let msgtype = message_type_of(event.raw())?;
    let edited_content =
        edited_content_for_message_type(&msgtype, body.trim(), formatted_body, mentions)?;
    let content = room
        .make_edit_event(event_id, edited_content)
        .await
        .map_err(|error| HubError::sdk("Failed to edit message", &error))?;
    timeline
        .send(content)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to edit message", &error))
}

fn message_type_of(event: &Raw<AnySyncTimelineEvent>) -> HubResult<MessageType> {
    match event.deserialize() {
        Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(
            SyncMessageLikeEvent::Original(message),
        ))) => Ok(message.content.msgtype),
        Ok(_) => Err(HubError::invalid("Only messages can be edited")),
        Err(error) => Err(HubError::invalid(format!("Invalid message: {error}"))),
    }
}

/// Whether the body (text-like messages) or caption (media messages) of a
/// message of this type can be replaced by an edit.
///
/// Voice messages are excluded: they are sent without a caption and no client
/// shows one, so an edit would only ever add invisible text.
pub(in crate::client) fn message_type_supports_edit(msgtype: &MessageType) -> bool {
    match msgtype {
        MessageType::Text(_)
        | MessageType::Emote(_)
        | MessageType::Notice(_)
        | MessageType::Image(_)
        | MessageType::File(_)
        | MessageType::Video(_) => true,
        MessageType::Audio(audio) => audio.voice.is_none(),
        _ => false,
    }
}

/// Builds the replacement content, keeping the original msgtype: text-like
/// messages get a new body, while media messages only get a new caption so the
/// attachment itself is preserved. An empty caption removes it.
fn edited_content_for_message_type(
    msgtype: &MessageType,
    body: &str,
    formatted_body: Option<String>,
    mentions: &[String],
) -> HubResult<EditedContent> {
    if !message_type_supports_edit(msgtype) {
        return Err(HubError::invalid("This message type cannot be edited"));
    }

    let mentions = mentions_from_user_ids(mentions);
    // Without HTML of its own, a plain edit's `* ` fallback gets an empty
    // `formatted_body`, and that `* ` is all some clients and pushes show.
    let html_or_escaped_body =
        |formatted_body: Option<String>| formatted_body.unwrap_or_else(|| plain_text_html(body));
    let content = match msgtype {
        MessageType::Text(_) => RoomMessageEventContentWithoutRelation::text_html(
            body,
            html_or_escaped_body(formatted_body),
        ),
        MessageType::Emote(_) => RoomMessageEventContentWithoutRelation::emote_html(
            body,
            html_or_escaped_body(formatted_body),
        ),
        MessageType::Notice(_) => RoomMessageEventContentWithoutRelation::notice_html(
            body,
            html_or_escaped_body(formatted_body),
        ),
        _ => {
            let caption = (!body.is_empty()).then(|| body.to_owned());
            let formatted_caption = caption
                .as_ref()
                .and(formatted_body)
                .map(FormattedBody::html);
            return Ok(EditedContent::MediaCaption {
                caption,
                formatted_caption,
                mentions: Some(mentions),
            });
        }
    };

    if body.is_empty() {
        return Err(HubError::invalid("Edited message cannot be empty"));
    }
    Ok(EditedContent::RoomMessage(content.add_mentions(mentions)))
}

/// Empty rather than absent without mentions: receivers fall back to matching
/// display names in the body when an event has no `m.mentions` at all.
fn mentions_from_user_ids(user_ids: &[String]) -> Mentions {
    Mentions::with_user_ids(
        user_ids
            .iter()
            .filter_map(|id| matrix_sdk::ruma::UserId::parse(id.as_str()).ok()),
    )
}

fn positive_uint(value: u32) -> Option<UInt> {
    if value == 0 {
        return None;
    }

    Some(UInt::from(value))
}

pub async fn delete_room_message(target: TimelineTarget<'_>, event_id: &str) -> HubResult<()> {
    let room_timeline = ensure_timeline(target).await?;

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?;
    let item_id = room_timeline
        .timeline
        .item_by_event_id(&event_id)
        .await
        .map(|item| item.identifier())
        .unwrap_or_else(|| TimelineEventItemId::EventId(event_id));

    room_timeline
        .timeline
        .redact(&item_id, None)
        .await
        .map_err(|error| HubError::sdk("Failed to delete message", &error))
}

/// Resends a local echo that failed to send. Recoverable failures (network)
/// pause the room's send queue, unrecoverable ones wedge the single request;
/// both are cleared here so a retry is meaningful in either case.
pub async fn retry_room_message(target: TimelineTarget<'_>, transaction_id: &str) -> HubResult<()> {
    if let Some(id) = streamed_upload_id(<&TransactionId>::from(transaction_id)) {
        return retry_transfer(&id).await;
    }
    let room_timeline = ensure_timeline(target).await?;
    let timeline = &room_timeline.timeline;
    let item = local_echo_by_transaction_id(timeline, transaction_id)
        .await
        .ok_or_else(|| HubError::not_found("Message is no longer pending"))?;

    if let Some(handle) = item.local_echo_send_handle() {
        handle
            .unwedge()
            .await
            .map_err(|error| HubError::sdk("Failed to retry message", &error))?;
    }
    resume_room_send_queue(timeline.room());
    Ok(())
}

/// Drops a local echo that has not reached the server.
pub async fn discard_unsent_room_message(
    target: TimelineTarget<'_>,
    transaction_id: &str,
) -> HubResult<()> {
    if let Some(id) = streamed_upload_id(<&TransactionId>::from(transaction_id)) {
        return cancel_transfer(&id).await.map(|_| ());
    }
    let room_timeline = ensure_timeline(target).await?;
    let item_id = TimelineEventItemId::TransactionId(transaction_id.into());
    let timeline = &room_timeline.timeline;
    timeline
        .redact(&item_id, None)
        .await
        .map_err(|error| HubError::sdk("Failed to discard message", &error))?;
    // Discarding the message that paused the queue is how the user unblocks
    // the ones waiting behind it.
    resume_room_send_queue(timeline.room());
    Ok(())
}

async fn local_echo_by_transaction_id(
    timeline: &matrix_sdk_ui::timeline::Timeline,
    transaction_id: &str,
) -> Option<EventTimelineItem> {
    timeline.items().await.iter().find_map(|item| {
        let event = item.as_event()?;
        (event.transaction_id()?.as_str() == transaction_id).then(|| event.clone())
    })
}

pub async fn report_room_message(
    room_id: &str,
    event_id: &str,
    reason: Option<String>,
) -> HubResult<()> {
    let client = current_client().await?;
    let room = known_room(&client, room_id)?;
    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?;
    let reason = reason.and_then(|reason| {
        let reason = reason.trim().to_string();
        (!reason.is_empty()).then_some(reason)
    });

    room.report_content(event_id, reason)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to report message", &error))
}

pub async fn send_room_poll(
    target: TimelineTarget<'_>,
    question: String,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
) -> HubResult<()> {
    let poll = poll_content(
        &question,
        answers,
        hide_results_until_closed,
        max_selections,
        |index, _| format!("meteor-answer-{index}"),
    )?;
    let room_timeline = ensure_timeline(target).await?;
    let content = NewUnstablePollStartEventContent::plain_text(poll_fallback_text(&poll), poll);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollStart(
            content.into(),
        ))
        .await
        .map_err(|error| HubError::sdk("Failed to send poll", &error))?;
    Ok(())
}

/// Replaces the question, answers, kind and maximum selections of the
/// user's own poll. An answer whose text is unchanged keeps its id, so a vote
/// that crosses the edit still counts for it; a new or reworded answer gets a
/// fresh id, so such a vote can never count for an answer it was not cast
/// for.
pub async fn edit_room_poll(
    target: TimelineTarget<'_>,
    poll_event_id: &str,
    question: String,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
) -> HubResult<PollEditOutcome> {
    let room_timeline = ensure_timeline(target).await?;
    let poll_event_id = EventId::parse(poll_event_id)
        .map_err(|error| HubError::invalid(format!("Invalid poll event id: {error}")))?;
    let item = room_timeline
        .timeline
        .item_by_event_id(&poll_event_id)
        .await
        .ok_or_else(|| HubError::not_found("The poll is not in the timeline"))?;
    let result = item
        .content()
        .as_poll()
        .ok_or_else(|| HubError::invalid("Only polls can be edited this way"))?
        .results();
    let poll = super::poll_outcomes::resolve_poll(Some(&poll_event_id), &result);
    if poll.is_closed {
        return Ok(PollEditOutcome::Ended);
    }
    if poll.votes.values().any(|voters| !voters.is_empty()) {
        return Ok(PollEditOutcome::HasVotes);
    }

    let poll = edited_poll_content(
        poll.content
            .answers
            .into_iter()
            .map(|answer| (answer.id, answer.text))
            .collect(),
        &question,
        answers,
        hide_results_until_closed,
        max_selections,
    )?;
    room_timeline
        .timeline
        .edit(
            &item.identifier(),
            EditedContent::PollStart {
                fallback_text: poll_fallback_text(&poll),
                new_content: poll,
            },
        )
        .await
        .map_err(|error| HubError::sdk("Failed to edit poll", &error))?;
    Ok(PollEditOutcome::Sent)
}

/// `original_answers` are (id, text) pairs.
fn edited_poll_content(
    mut original_answers: Vec<(String, String)>,
    question: &str,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
) -> HubResult<UnstablePollStartContentBlock> {
    poll_content(
        question,
        answers,
        hide_results_until_closed,
        max_selections,
        |_, text| match original_answers
            .iter()
            .position(|(_, original_text)| original_text == text)
        {
            Some(position) => original_answers.swap_remove(position).0,
            None => format!("meteor-answer-{}", TransactionId::new()),
        },
    )
}

#[cfg(test)]
pub(in crate::client) fn poll_content_for_test(
    question: &str,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
) -> HubResult<UnstablePollStartContentBlock> {
    poll_content(
        question,
        answers,
        hide_results_until_closed,
        max_selections,
        |index, _| format!("meteor-answer-{index}"),
    )
}

#[cfg(test)]
pub(in crate::client) fn edited_poll_content_for_test(
    original_answers: Vec<(String, String)>,
    answers: Vec<String>,
) -> HubResult<UnstablePollStartContentBlock> {
    edited_poll_content(original_answers, "Q", answers, false, 1)
}

/// MSC3381 allows up to 20 answers; `max_selections` is clamped into
/// 1..=answers, as the poll could otherwise never be answered in full.
fn poll_content(
    question: &str,
    answers: Vec<String>,
    hide_results_until_closed: bool,
    max_selections: u32,
    mut answer_id: impl FnMut(usize, &str) -> String,
) -> HubResult<UnstablePollStartContentBlock> {
    let question = question.trim();
    if question.is_empty() {
        return Err(HubError::invalid("Poll question cannot be empty"));
    }

    let answers = answers
        .into_iter()
        .map(|answer| answer.trim().to_string())
        .filter(|answer| !answer.is_empty())
        .take(20)
        .enumerate()
        .map(|(index, answer)| UnstablePollAnswer::new(answer_id(index, &answer), answer))
        .collect::<Vec<_>>();
    if answers.len() < 2 {
        return Err(HubError::invalid("A poll needs at least two answers"));
    }
    let max_selections = max_selections.clamp(1, answers.len() as u32);

    let answers = UnstablePollAnswers::try_from(answers)
        .map_err(|_| HubError::invalid("A poll can contain between 1 and 20 answers"))?;
    let mut poll = UnstablePollStartContentBlock::new(question, answers);
    poll.kind = if hide_results_until_closed {
        PollKind::Undisclosed
    } else {
        PollKind::Disclosed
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

pub async fn end_room_poll(target: TimelineTarget<'_>, poll_event_id: &str) -> HubResult<()> {
    let room_timeline = ensure_timeline(target).await?;
    let poll_event_id = matrix_sdk::ruma::EventId::parse(poll_event_id)
        .map_err(|error| HubError::invalid(format!("Invalid poll event id: {error}")))?;
    let content = UnstablePollEndEventContent::new("Poll ended", poll_event_id);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollEnd(content))
        .await
        .map_err(|error| HubError::sdk("Failed to end poll", &error))?;
    Ok(())
}

/// Sends the user's whole choice, which replaces their earlier one. An empty
/// choice withdraws their vote, as MSC3381 counts a response without a valid
/// answer as none.
pub async fn send_room_poll_vote(
    target: TimelineTarget<'_>,
    poll_event_id: &str,
    answer_ids: Vec<String>,
) -> HubResult<()> {
    let answer_ids = answer_ids
        .into_iter()
        .map(|answer_id| answer_id.trim().to_string())
        .filter(|answer_id| !answer_id.is_empty())
        .collect::<Vec<_>>();

    let room_timeline = ensure_timeline(target).await?;
    let poll_event_id = matrix_sdk::ruma::EventId::parse(poll_event_id)
        .map_err(|error| HubError::invalid(format!("Invalid poll event id: {error}")))?;
    let content = UnstablePollResponseEventContent::new(answer_ids, poll_event_id);

    room_timeline
        .timeline
        .send(AnyMessageLikeEventContent::UnstablePollResponse(content))
        .await
        .map_err(|error| HubError::sdk("Failed to send poll vote", &error))?;
    Ok(())
}

/// Forwards the selected events of one room or thread timeline to each target
/// room, in chronological order. Targets are independent: a failure in one
/// room is reported in its result and does not stop the others.
pub async fn forward_room_messages(
    source: TimelineTarget<'_>,
    source_event_ids: &[String],
    target_room_ids: &[String],
) -> HubResult<ForwardMessagesResultData> {
    let source_timeline = ensure_timeline(source).await?;

    let mut forwardable = Vec::with_capacity(source_event_ids.len());
    let mut skipped_event_ids = Vec::new();
    for source_event_id in source_event_ids {
        let item = match matrix_sdk::ruma::EventId::parse(source_event_id) {
            Ok(event_id) => source_timeline.timeline.item_by_event_id(&event_id).await,
            Err(_) => None,
        };
        match item
            .as_ref()
            .and_then(|item| forwarded_content(item).map(|content| (item.timestamp(), content)))
        {
            Some(entry) => forwardable.push(entry),
            None => skipped_event_ids.push(source_event_id.clone()),
        }
    }
    if forwardable.is_empty() {
        return Err(HubError::invalid(
            "None of the selected messages can be forwarded",
        ));
    }
    let contents = in_chronological_order(forwardable);

    let client = current_client().await?;
    let mut targets = Vec::with_capacity(target_room_ids.len());
    for target_room_id in target_room_ids {
        let (forwarded_count, error) = match joined_room(&client, target_room_id) {
            Ok(room) => enqueue_forwarded_contents(&room, &contents).await,
            Err(error) => (0, Some(error)),
        };
        targets.push(ForwardTargetResultData {
            room_id: target_room_id.clone(),
            forwarded_count,
            error_code: error.as_ref().map(|error| error.code),
            error: error.map(|error| error.message),
        });
    }

    Ok(ForwardMessagesResultData {
        targets,
        skipped_event_ids,
    })
}

/// Uses the room's send queue rather than a timeline so that forwarding to
/// many rooms does not build and subscribe a timeline for each of them; an
/// open timeline of the target room still shows the local echoes.
async fn enqueue_forwarded_contents(
    room: &Room,
    contents: &[ForwardedContent],
) -> (u32, Option<HubError>) {
    let send_queue = room.send_queue();
    let mut forwarded_count = 0;
    for content in contents {
        let sent = match content {
            ForwardedContent::Typed(content) => send_queue.send((**content).clone()).await,
            ForwardedContent::SpoilerMedia(content) => {
                send_queue
                    .send_raw(content.clone(), "m.room.message".to_owned())
                    .await
            }
        };
        if let Err(error) = sent {
            return (
                forwarded_count,
                Some(HubError::sdk("Failed to forward message", &error)),
            );
        }
        forwarded_count += 1;
    }
    (forwarded_count, None)
}

fn in_chronological_order<T>(mut entries: Vec<(MilliSecondsSinceUnixEpoch, T)>) -> Vec<T> {
    entries.sort_by_key(|(timestamp, _)| *timestamp);
    entries.into_iter().map(|(_, content)| content).collect()
}

/// Typed ruma content drops the unknown MSC4193 keys, so spoiler media is
/// forwarded as raw JSON to stay hidden in the target room.
enum ForwardedContent {
    Typed(Box<AnyMessageLikeEventContent>),
    SpoilerMedia(Raw<AnyMessageLikeEventContent>),
}

fn forwarded_content(item: &EventTimelineItem) -> Option<ForwardedContent> {
    let content = forwardable_content(item.content())?;
    let spoiler = item
        .original_json()
        .and_then(|json| media_spoiler_from_event_json(json.json().get()));
    match (&content, spoiler) {
        (AnyMessageLikeEventContent::RoomMessage(message), Some(spoiler))
            if matches!(
                message.msgtype,
                MessageType::Image(_) | MessageType::Video(_)
            ) =>
        {
            with_media_spoiler(message, spoiler).map(ForwardedContent::SpoilerMedia)
        }
        _ => Some(ForwardedContent::Typed(Box::new(content))),
    }
}

fn with_media_spoiler(
    message: &RoomMessageEventContent,
    spoiler: MediaSpoiler,
) -> Option<Raw<AnyMessageLikeEventContent>> {
    let mut json = serde_json::to_value(message).ok()?;
    json[MSC4193_SPOILER_KEY] = true.into();
    if let Some(reason) = spoiler.reason {
        json[MSC4193_SPOILER_REASON_KEY] = reason.into();
    }
    serde_json::value::to_raw_value(&json)
        .ok()
        .map(Raw::from_json)
}

/// Whether [`forwardable_content`] would produce content, without cloning it.
pub(in crate::client) fn is_forwardable(content: &TimelineItemContent) -> bool {
    !content.is_redacted()
        && (content
            .as_message()
            .is_some_and(|message| message_type_is_forwardable(message.msgtype()))
            || content.as_sticker().is_some()
            || content.as_poll().is_some())
}

/// The content of a timeline item as a fresh event: the latest edit, without
/// reply/thread relations or mentions, so the copy stands on its own and
/// does not ping anyone again. Media keep their (possibly encrypted) source,
/// so nothing is re-uploaded.
fn forwardable_content(content: &TimelineItemContent) -> Option<AnyMessageLikeEventContent> {
    if content.is_redacted() {
        return None;
    }
    if let Some(message) = content.as_message() {
        return forwarded_message_content(message.msgtype()).map(Into::into);
    }
    if let Some(sticker) = content.as_sticker() {
        let original = sticker.content();
        return Some(AnyMessageLikeEventContent::Sticker(
            StickerEventContent::with_source(
                original.body.clone(),
                original.info.clone(),
                original.source.clone(),
            ),
        ));
    }
    content.as_poll().map(|poll| {
        let content: NewUnstablePollStartEventContent = poll.clone().into();
        AnyMessageLikeEventContent::UnstablePollStart(content.into())
    })
}

fn forwarded_message_content(msgtype: &MessageType) -> Option<RoomMessageEventContent> {
    message_type_is_forwardable(msgtype)
        .then(|| RoomMessageEventContent::new(msgtype.clone()).add_mentions(Mentions::new()))
}

fn message_type_is_forwardable(msgtype: &MessageType) -> bool {
    !matches!(msgtype, MessageType::VerificationRequest(_))
}

/// Toggles the user's reaction `reaction_key` on an event.
///
/// `Timeline::toggle_reaction` can only send a bare annotation, so adding a
/// custom image reaction with an MSC4027 shortcode queues the event content
/// itself. It goes through the same send queue the SDK uses, so the local echo
/// and removing the reaction again behave like for emoji.
pub async fn toggle_room_message_reaction(
    target: TimelineTarget<'_>,
    event_id: &str,
    reaction_key: &str,
    shortcode: Option<&str>,
) -> HubResult<bool> {
    let reaction_key = reaction_key.trim();
    if reaction_key.is_empty() {
        return Err(HubError::invalid("Reaction cannot be empty"));
    }

    let room_timeline = ensure_timeline(target).await?;

    let event_id = matrix_sdk::ruma::EventId::parse(event_id)
        .map_err(|error| HubError::invalid(format!("Invalid event id: {error}")))?;
    let item = room_timeline.timeline.item_by_event_id(&event_id).await;

    let shortcode_to_send = shortcode
        .filter(|_| is_image_reaction_key(reaction_key))
        .and_then(wire_shortcode);
    if let (Some(shortcode), Some(item)) = (shortcode_to_send, &item)
        && item.is_remote_event()
        && !has_own_reaction(
            item,
            room_timeline.timeline.room().own_user_id(),
            reaction_key,
        )
    {
        send_image_reaction(&room_timeline.timeline, &event_id, reaction_key, &shortcode).await?;
        return Ok(true);
    }

    let item_id = item
        .map(|item| item.identifier())
        .unwrap_or_else(|| TimelineEventItemId::EventId(event_id));

    room_timeline
        .timeline
        .toggle_reaction(&item_id, reaction_key)
        .await
        .map_err(|error| HubError::sdk("Failed to update reaction", &error))
}

fn has_own_reaction(item: &EventTimelineItem, own_user_id: &UserId, key: &str) -> bool {
    item.content()
        .reactions()
        .and_then(|reactions| reactions.get(key))
        .is_some_and(|by_sender| by_sender.contains_key(own_user_id))
}

async fn send_image_reaction(
    timeline: &Timeline,
    target_event_id: &EventId,
    key: &str,
    shortcode: &str,
) -> HubResult<()> {
    let content = image_reaction_content(target_event_id, key, shortcode);
    let content = Raw::new(&content)
        .map_err(|error| HubError::sdk("Failed to encode reaction", &error))?
        .cast_unchecked();
    remember_sent_shortcode(key, shortcode);
    timeline
        .room()
        .send_queue()
        .send_raw(content, MessageLikeEventType::Reaction.to_string())
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to update reaction", &error))
}

fn image_reaction_content(
    target_event_id: &EventId,
    key: &str,
    shortcode: &str,
) -> serde_json::Value {
    serde_json::json!({
        "m.relates_to": {
            "rel_type": "m.annotation",
            "event_id": target_event_id,
            "key": key,
        },
        SHORTCODE_FIELD: shortcode,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::session::lifecycle::{
        current_session, replace_session_for_tests, run_in_session,
    };
    use crate::client::testing::{
        homeserver::{RECORDED_ROOM_ID, ROOM_ID, Route, recorded_client, routed_client},
        scratch_dir,
    };

    fn test_image() -> ImageAttachment {
        ImageAttachment {
            file_name: "a.png".into(),
            mime_type: "image/png".into(),
            width: 1,
            height: 1,
            caption: None,
            send_original: false,
        }
    }

    fn main_timeline() -> TimelineTarget<'static> {
        TimelineTarget {
            room_id: "!room:example.org",
            thread_root_event_id: None,
            focused_event_id: None,
        }
    }

    #[test]
    fn emotes_go_out_as_m_emote_with_their_html_and_mentions() {
        let content = build_message_content(OutgoingText {
            body: "waves at Bob".to_owned(),
            formatted_body: Some(
                "waves at <a href=\"https://matrix.to/#/@bob:localhost\">Bob</a>".to_owned(),
            ),
            mentions: vec!["@bob:localhost".to_owned()],
            is_emote: true,
        });
        let MessageType::Emote(emote) = &content.msgtype else {
            panic!("expected an emote: {:?}", content.msgtype);
        };
        assert_eq!(emote.body, "waves at Bob");
        assert!(
            emote
                .formatted
                .as_ref()
                .is_some_and(|formatted| formatted.body.contains("matrix.to"))
        );
        assert!(
            content
                .mentions
                .is_some_and(|mentions| mentions.user_ids.len() == 1)
        );

        let plain = build_message_content(OutgoingText {
            is_emote: true,
            ..OutgoingText::plain("shrugs")
        });
        assert!(matches!(plain.msgtype, MessageType::Emote(emote) if emote.formatted.is_none()));
        assert!(matches!(
            build_message_content(OutgoingText::plain("hi")).msgtype,
            MessageType::Text(_)
        ));
    }

    #[test]
    fn attachments_reply_like_the_timeline_would() {
        let root = matrix_sdk::ruma::owned_event_id!("$root:example.org");
        let reply = matrix_sdk::ruma::owned_event_id!("$reply:example.org");
        let latest = matrix_sdk::ruma::owned_event_id!("$latest:example.org");
        let inferred = |thread_root, in_reply_to, latest_event_id| {
            attachment_reply(thread_root, in_reply_to, latest_event_id)
                .map(|reply| (reply.event_id, format!("{:?}", reply.enforce_thread)))
        };
        let threaded = |is_reply| format!("{:?}", EnforceThread::Threaded(is_reply));

        assert_eq!(
            inferred(Some(root.clone()), Some(reply.clone()), None),
            Some((reply.clone(), threaded(ReplyWithinThread::Yes)))
        );
        assert_eq!(
            inferred(None, Some(reply.clone()), None),
            Some((reply, format!("{:?}", EnforceThread::MaybeThreaded)))
        );
        assert_eq!(
            inferred(Some(root.clone()), None, Some(latest.clone())),
            Some((latest, threaded(ReplyWithinThread::No)))
        );
        assert_eq!(
            inferred(Some(root.clone()), None, None),
            Some((root, threaded(ReplyWithinThread::No)))
        );
        assert_eq!(inferred(None, None, None), None);
    }

    #[tokio::test]
    async fn attachments_reject_an_invalid_thread_root() {
        let target = TimelineTarget {
            room_id: "!room:example.org",
            thread_root_event_id: Some("not an event id"),
            focused_event_id: None,
        };
        let audio = send_room_audio(
            target,
            "a.ogg".into(),
            "audio/ogg".into(),
            "/nonexistent/a.ogg".into(),
            1000,
            None,
        )
        .await;
        let file = send_room_file(
            target,
            "a.txt".into(),
            "text/plain".into(),
            "/nonexistent/a.txt".into(),
            1,
            None,
            None,
        )
        .await;

        for result in [audio, file] {
            assert_eq!(
                result.err().map(|error| error.code),
                Some(ErrorCode::Invalid)
            );
        }
    }

    #[tokio::test]
    async fn sends_report_why_they_failed() {
        let invalid_reply = || Some("not an event id".to_owned());

        let message =
            send_room_message(main_timeline(), OutgoingText::plain("hi"), invalid_reply()).await;
        let image = send_room_image(
            main_timeline(),
            test_image(),
            AttachmentBytes::Memory(vec![1]),
            invalid_reply(),
        )
        .await;
        let audio = send_room_audio(
            main_timeline(),
            "a.ogg".into(),
            "audio/ogg".into(),
            "/nonexistent/a.ogg".into(),
            1000,
            invalid_reply(),
        )
        .await;
        let file = send_room_file(
            main_timeline(),
            "a.txt".into(),
            "text/plain".into(),
            "/nonexistent/a.txt".into(),
            1,
            None,
            invalid_reply(),
        )
        .await;

        for result in [message, image, audio, file] {
            assert_eq!(
                result.err().map(|error| error.code),
                Some(ErrorCode::Invalid)
            );
        }
    }
    #[tokio::test]
    async fn a_file_that_grows_after_its_size_check_is_refused() {
        let dir = scratch_dir("attachment-growth");
        let path = dir.join("a.ogg");
        std::fs::write(&path, b"voice")
            .unwrap_or_else(|error| unreachable!("writing the attachment failed: {error}"));
        let (file, size) = open_attachment_file(&path, "a.ogg")
            .unwrap_or_else(|error| unreachable!("opening the attachment failed: {error:?}"));
        std::fs::write(&path, b"voice and more")
            .unwrap_or_else(|error| unreachable!("growing the attachment failed: {error}"));

        let read = read_attachment_file(file, size, "a.ogg").await;

        assert!(matches!(read, Err(error) if error.code == ErrorCode::Invalid));
    }

    #[tokio::test]
    async fn attachments_are_read_from_their_file() {
        let (client, _) = recorded_client("ATTACHMENT_FILE").await;
        let dir = scratch_dir("attachment");
        let path = dir.join("a.ogg");
        std::fs::write(&path, b"voice")
            .unwrap_or_else(|error| unreachable!("writing the attachment failed: {error}"));

        let from_file = AttachmentBytes::File(path.clone())
            .load(&client, "a.ogg", None)
            .await;
        std::fs::write(&path, b"")
            .unwrap_or_else(|error| unreachable!("truncating the attachment failed: {error}"));
        let empty_file = AttachmentBytes::File(path.clone())
            .load(&client, "a.ogg", None)
            .await;
        std::fs::remove_file(&path)
            .unwrap_or_else(|error| unreachable!("removing the attachment failed: {error}"));
        let missing_file = AttachmentBytes::File(path)
            .load(&client, "a.ogg", None)
            .await;

        assert_eq!(from_file.ok().as_deref(), Some(&b"voice"[..]));
        assert!(empty_file.is_err());
        assert!(missing_file.is_err());
        assert_eq!(
            AttachmentBytes::Memory(b"edited".to_vec())
                .load(&client, "a.png", None)
                .await
                .ok()
                .as_deref(),
            Some(&b"edited"[..])
        );
    }

    /// The test homeserver accepts uploads of up to 1 MB.
    const OVER_UPLOAD_LIMIT: usize = 1_000_001;

    #[tokio::test]
    async fn an_image_over_the_upload_limit_is_refused_before_it_is_queued() {
        let (client, requests) = recorded_client("IMAGE_TOO_LARGE").await;
        let Some(room) = client.get_room(
            &matrix_sdk::ruma::RoomId::parse(RECORDED_ROOM_ID)
                .unwrap_or_else(|error| unreachable!("the test room id is valid: {error}")),
        ) else {
            panic!("the test room is missing");
        };

        let sent = send_test_image(&room, vec![0; OVER_UPLOAD_LIMIT]).await;

        assert_eq!(
            sent.err().map(|error| error.code),
            Some(ErrorCode::TooLarge)
        );
        assert!(
            !requests
                .beyond_sync()
                .iter()
                .any(|line| line.contains("/media/v3/upload")),
            "the image was uploaded: {:?}",
            requests.beyond_sync()
        );
    }

    /// Where memory is overcommitted, allocating for a terabyte succeeds and
    /// reading it fills the machine. With this the test aborts instead. Every
    /// test has its own process, so no other test is affected.
    #[cfg(target_os = "linux")]
    fn limit_address_space() {
        const LIMIT: libc::rlim_t = 16 << 30;
        let limit = libc::rlimit {
            rlim_cur: LIMIT,
            rlim_max: LIMIT,
        };
        // SAFETY: `limit` outlives the call, which only reads it.
        assert_eq!(unsafe { libc::setrlimit(libc::RLIMIT_AS, &limit) }, 0);
    }

    #[cfg(not(target_os = "linux"))]
    fn limit_address_space() {}

    /// Reading a file this size would abort the test, so getting an answer at
    /// all shows it was left unread. It takes no space on disk.
    fn sparse_photo(dir: &Path) -> PathBuf {
        const ONE_TERABYTE: u64 = 1 << 40;
        limit_address_space();
        let path = dir.join("huge.jpg");
        let file = std::fs::File::create(&path)
            .unwrap_or_else(|error| unreachable!("creating the file failed: {error}"));
        std::io::Write::write_all(&mut &file, &[0xFF, 0xD8, 0xFF, 0xE0])
            .unwrap_or_else(|error| unreachable!("writing the file failed: {error}"));
        file.set_len(ONE_TERABYTE)
            .unwrap_or_else(|error| unreachable!("growing the file failed: {error}"));
        path
    }

    async fn refusal_of(client: &Client, path: PathBuf, send_original: bool) -> Option<ErrorCode> {
        load_outgoing_image(
            client,
            AttachmentBytes::File(path),
            "huge.jpg",
            send_original,
        )
        .await
        .err()
        .map(|error| error.code)
    }

    #[tokio::test]
    async fn a_file_past_what_can_be_processed_is_too_large_when_it_cannot_go_as_it_is() {
        let (client, _) = recorded_client("IMAGE_INPUT_LIMIT").await;
        let dir = scratch_dir("image-input-limit");
        let path = sparse_photo(&dir);

        assert_eq!(
            refusal_of(&client, path.clone(), false).await,
            Some(ErrorCode::TooLarge)
        );
        assert_eq!(
            refusal_of(&client, path, true).await,
            Some(ErrorCode::TooLarge)
        );
    }

    #[tokio::test]
    async fn a_file_past_what_can_be_processed_waits_for_the_original_switch() {
        let (client, _) = routed_client(RECORDED_ROOM_ID, |request_line| {
            request_line
                .contains("/media/config")
                .then(|| Route::ok(serde_json::json!({ "m.upload.size": 1u64 << 45 })))
        })
        .await;
        let dir = scratch_dir("image-input-limit-original");

        assert_eq!(
            refusal_of(&client, sparse_photo(&dir), false).await,
            Some(ErrorCode::MetadataNotRemovable)
        );
    }

    #[tokio::test]
    async fn a_file_that_is_no_image_is_refused_by_its_first_bytes() {
        let (client, _) = recorded_client("IMAGE_SIGNATURE").await;
        let dir = scratch_dir("image-signature");
        let path = dir.join("a.jpg");
        std::fs::write(&path, b"plain text")
            .unwrap_or_else(|error| unreachable!("writing the file failed: {error}"));

        assert_eq!(
            refusal_of(&client, path.clone(), false).await,
            Some(ErrorCode::MetadataNotRemovable)
        );
        let original =
            load_outgoing_image(&client, AttachmentBytes::File(path), "a.jpg", true).await;
        assert_eq!(
            original.ok().map(|image| image.bytes),
            Some(b"plain text".to_vec())
        );
    }

    #[tokio::test]
    async fn an_undecodable_image_too_large_to_go_as_it_is_says_so() {
        let (client, _) = recorded_client("IMAGE_UNDECODABLE").await;
        let bytes = [&[0xFF, 0xD8, 0xFF, 0xE0][..], &vec![0; OVER_UPLOAD_LIMIT]].concat();

        let refused =
            load_outgoing_image(&client, AttachmentBytes::Memory(bytes), "a.jpg", false).await;

        assert_eq!(
            refused.err().map(|error| error.code),
            Some(ErrorCode::TooLarge)
        );
    }

    #[tokio::test]
    async fn a_file_is_checked_against_the_upload_limit_and_its_picked_size() {
        let (client, _) = recorded_client("FILE_CHECKS").await;
        let dir = scratch_dir("attachment-limit");
        let path = dir.join("a.ogg");
        std::fs::write(&path, vec![0; OVER_UPLOAD_LIMIT])
            .unwrap_or_else(|error| unreachable!("writing the attachment failed: {error}"));

        let too_large = AttachmentBytes::File(path.clone())
            .load(&client, "big.bin", Some(OVER_UPLOAD_LIMIT as u64))
            .await;
        std::fs::write(&path, b"small")
            .unwrap_or_else(|error| unreachable!("writing the attachment failed: {error}"));
        let changed = AttachmentBytes::File(path.clone())
            .load(&client, "small.bin", Some(4))
            .await;

        assert_eq!(
            too_large.err().map(|error| error.code),
            Some(ErrorCode::TooLarge)
        );
        assert_eq!(
            changed.err().map(|error| error.code),
            Some(ErrorCode::Invalid)
        );
    }

    async fn client_of_device(device_id: &str) -> Client {
        let client = Client::builder()
            .homeserver_url("http://127.0.0.1:1")
            .build()
            .await
            .unwrap_or_else(|error| unreachable!("building the client failed: {error:?}"));
        let session = matrix_sdk::authentication::matrix::MatrixSession {
            meta: matrix_sdk::SessionMeta {
                user_id: matrix_sdk::ruma::owned_user_id!("@me:localhost"),
                device_id: device_id.into(),
            },
            tokens: matrix_sdk::SessionTokens {
                access_token: "token".to_owned(),
                refresh_token: None,
            },
        };
        client
            .restore_session(session)
            .await
            .unwrap_or_else(|error| unreachable!("restoring the session failed: {error:?}"));
        client
    }

    #[tokio::test]
    async fn a_later_login_of_the_same_account_is_another_session() {
        let first_login = client_of_device("FIRST").await;
        let second_login = client_of_device("SECOND").await;
        let logged_out = Client::builder()
            .homeserver_url("http://127.0.0.1:1")
            .build()
            .await
            .unwrap_or_else(|error| unreachable!("building the client failed: {error:?}"));

        assert!(crate::client::session::lifecycle::is_same_session(
            &first_login,
            &first_login.clone()
        ));
        assert!(!crate::client::session::lifecycle::is_same_session(
            &first_login,
            &second_login
        ));
        assert!(!crate::client::session::lifecycle::is_same_session(
            &logged_out,
            &logged_out.clone()
        ));
    }

    fn assert_session_ended(result: HubResult<()>, send: &str) {
        match result {
            Err(error) => assert_eq!(error.code, ErrorCode::SessionEnded, "{send}"),
            Ok(()) => panic!("{send} was sent by the next session"),
        }
    }

    #[tokio::test]
    async fn attachments_from_a_replaced_session_are_not_sent() {
        let dir = scratch_dir("stale-attachment");
        let path = dir.join("a.ogg");
        std::fs::write(&path, b"voice")
            .unwrap_or_else(|error| unreachable!("writing the attachment failed: {error:?}"));
        let source_path = || path.to_string_lossy().into_owned();
        let issued = current_session();
        replace_session_for_tests();

        let audio = run_in_session(
            issued,
            send_room_audio(
                main_timeline(),
                "a.ogg".into(),
                "audio/ogg".into(),
                source_path(),
                1000,
                None,
            ),
        )
        .await;
        let image = run_in_session(
            issued,
            send_room_image(
                main_timeline(),
                test_image(),
                AttachmentBytes::File(path.clone()),
                None,
            ),
        )
        .await;
        let spoiler_image = run_in_session(
            issued,
            send_room_spoiler_image(
                main_timeline(),
                SpoilerImage {
                    file_name: "a.png".to_owned(),
                    mime_type: "image/png".to_owned(),
                    width: 1,
                    height: 1,
                    caption: None,
                    spoiler: MediaSpoiler::default(),
                    send_original: false,
                },
                AttachmentBytes::File(path.clone()),
                None,
            ),
        )
        .await;
        let file = run_in_session(
            issued,
            send_room_file(
                main_timeline(),
                "a.txt".into(),
                "text/plain".into(),
                source_path(),
                5,
                None,
                None,
            ),
        )
        .await;

        assert_session_ended(audio, "audio");
        assert_session_ended(image, "image");
        assert_session_ended(spoiler_image, "spoiler image");
        assert_session_ended(file, "file");
    }

    #[tokio::test]
    async fn an_attachment_read_into_a_replaced_session_is_not_queued() {
        let issued = current_session();
        let result = run_in_session(issued, async {
            replace_session_for_tests();
            queue_attachment(
                main_timeline(),
                QueuedAttachment {
                    file_name: "a.ogg".into(),
                    mime_type: mime::APPLICATION_OCTET_STREAM,
                    bytes: b"voice".to_vec(),
                    info: AttachmentKind::File(BaseFileInfo { size: None }),
                    caption: None,
                    retry_source: None,
                },
                AttachmentRelations::parse(main_timeline(), None).unwrap_or_else(|error| {
                    unreachable!("the main timeline has valid relations: {error:?}")
                }),
                "Failed to send audio",
            )
            .await
        })
        .await;

        assert_session_ended(result, "audio");
    }

    use matrix_sdk::ruma::{
        events::room::{
            MediaSource,
            message::{
                AudioMessageEventContent, FileMessageEventContent, NoticeMessageEventContent,
                UnstableVoiceContentBlock,
            },
        },
        owned_mxc_uri,
    };

    #[test]
    fn spoiler_image_content_carries_msc4193_keys() {
        let image = SpoilerImage {
            file_name: "cat.png".to_owned(),
            mime_type: "image/png".to_owned(),
            width: 40,
            height: 30,
            caption: None,
            spoiler: MediaSpoiler {
                reason: Some("ending".to_owned()),
            },
            send_original: false,
        };
        let content = spoiler_image_content(
            &image,
            "image/png",
            1234,
            "url",
            "mxc://localhost/abc".into(),
            None,
            Some(reply_relation("$reply")),
        );
        assert_eq!(content["msgtype"], "m.image");
        assert_eq!(content["url"], "mxc://localhost/abc");
        assert_eq!(content["body"], "cat.png");
        assert_eq!(content["info"]["mimetype"], "image/png");
        assert_eq!(content["info"]["size"], 1234);
        assert_eq!(content["info"]["w"], 40);
        assert_eq!(content[MSC4193_SPOILER_KEY], true);
        assert_eq!(content[MSC4193_SPOILER_REASON_KEY], "ending");
        assert_eq!(
            content["m.relates_to"]["m.in_reply_to"]["event_id"],
            "$reply"
        );
        let parsed = serde_json::from_value::<RoomMessageEventContent>(content);
        assert!(matches!(
            parsed.map(|content| content.msgtype),
            Ok(MessageType::Image(_))
        ));
    }

    #[test]
    fn a_compressed_image_is_retried_from_memory_and_an_untouched_one_from_its_file() {
        let path = PathBuf::from("/photos/cat.png");

        assert!(matches!(
            image_retry_source(Some(path.clone()), true, b"copy"),
            RetrySource::Memory(bytes) if bytes.as_slice() == b"copy"
        ));
        assert!(matches!(
            image_retry_source(Some(path.clone()), false, b"file"),
            RetrySource::File { path: kept, size: 4 } if kept == path
        ));
    }

    #[test]
    fn spoiler_image_content_describes_its_thumbnail() {
        let image = SpoilerImage {
            file_name: "cat.jpg".to_owned(),
            mime_type: "image/jpeg".to_owned(),
            width: 2000,
            height: 1000,
            caption: None,
            spoiler: MediaSpoiler::default(),
            send_original: false,
        };
        let thumbnail = UploadedThumbnail {
            key: "thumbnail_url",
            value: "mxc://localhost/thumb".into(),
            info: serde_json::json!({ "w": 800, "h": 400 }),
        };

        let content = spoiler_image_content(
            &image,
            "image/jpeg",
            1234,
            "url",
            "mxc://localhost/abc".into(),
            Some(thumbnail),
            None,
        );

        assert_eq!(content["info"]["thumbnail_url"], "mxc://localhost/thumb");
        assert_eq!(content["info"]["thumbnail_info"]["w"], 800);
    }

    #[test]
    fn spoiler_image_content_without_reason_or_size() {
        let image = SpoilerImage {
            file_name: "x.png".to_owned(),
            mime_type: "image/png".to_owned(),
            width: 0,
            height: 0,
            caption: None,
            spoiler: MediaSpoiler::default(),
            send_original: false,
        };
        let content = spoiler_image_content(
            &image,
            "image/png",
            1,
            "url",
            "mxc://a/b".into(),
            None,
            None,
        );
        assert!(content.get(MSC4193_SPOILER_REASON_KEY).is_none());
        assert!(content["info"].get("w").is_none());
        assert!(content.get("m.relates_to").is_none());
    }

    #[test]
    fn spoiler_image_caption_is_the_body_and_keeps_the_file_name() {
        let image = SpoilerImage {
            file_name: "x.png".to_owned(),
            mime_type: "image/png".to_owned(),
            width: 0,
            height: 0,
            caption: Some("Look at this".to_owned()),
            spoiler: MediaSpoiler::default(),
            send_original: false,
        };
        let content = spoiler_image_content(
            &image,
            "image/png",
            1,
            "url",
            "mxc://a/b".into(),
            None,
            None,
        );
        assert_eq!(content["body"], "Look at this");
        assert_eq!(content["filename"], "x.png");
        let parsed = serde_json::from_value::<RoomMessageEventContent>(content);
        let caption = match parsed.map(|content| content.msgtype) {
            Ok(MessageType::Image(image)) => image.caption().map(str::to_owned),
            other => panic!("not an image: {other:?}"),
        };
        assert_eq!(caption.as_deref(), Some("Look at this"));
    }

    #[test]
    fn forwarded_spoiler_media_keeps_msc4193_keys() -> Result<(), serde_json::Error> {
        let message = RoomMessageEventContent::new(MessageType::Image(
            matrix_sdk::ruma::events::room::message::ImageMessageEventContent::plain(
                "cat.png".to_owned(),
                owned_mxc_uri!("mxc://localhost/cat"),
            ),
        ));
        let spoiler = MediaSpoiler {
            reason: Some("ending".to_owned()),
        };
        let raw = with_media_spoiler(&message, spoiler.clone());
        let content = serde_json::from_str::<serde_json::Value>(
            raw.as_ref().map_or("null", |raw| raw.json().get()),
        )?;
        assert_eq!(content["msgtype"], "m.image");
        assert_eq!(content["url"], "mxc://localhost/cat");
        assert_eq!(
            crate::client::messages::spoilers::media_spoiler_from_content(&content),
            Some(spoiler)
        );
        Ok(())
    }

    #[test]
    fn thread_relation_falls_back_to_the_latest_thread_event() {
        let relation = thread_relation("$root", None, Some("$latest"));
        assert_eq!(relation["rel_type"], "m.thread");
        assert_eq!(relation["event_id"], "$root");
        assert_eq!(relation["is_falling_back"], true);
        assert_eq!(relation["m.in_reply_to"]["event_id"], "$latest");
    }

    #[test]
    fn thread_relation_keeps_an_explicit_reply() {
        let relation = thread_relation("$root", Some("$quoted"), Some("$latest"));
        assert_eq!(relation["is_falling_back"], false);
        assert_eq!(relation["m.in_reply_to"]["event_id"], "$quoted");
    }

    fn file_message() -> MessageType {
        MessageType::File(FileMessageEventContent::plain(
            "report.pdf".to_owned(),
            owned_mxc_uri!("mxc://localhost/file"),
        ))
    }

    fn says_nobody_is_mentioned(mentions: Option<Mentions>) -> bool {
        mentions.is_some_and(|mentions| mentions.user_ids.is_empty() && !mentions.room)
    }

    /// The event a text edit puts on the wire, as raw JSON.
    fn sent_edit(
        msgtype: &MessageType,
        formatted_body: Option<String>,
        mentions: &[String],
    ) -> serde_json::Value {
        let Ok(EditedContent::RoomMessage(content)) =
            edited_content_for_message_type(msgtype, "1 < 2\nnew", formatted_body, mentions)
        else {
            panic!("expected a room message edit");
        };
        let original = matrix_sdk::ruma::owned_event_id!("$original");
        let event = content.make_replacement(
            matrix_sdk::ruma::events::room::message::ReplacementMetadata::new(original, None),
        );
        serde_json::to_value(event).unwrap_or_else(|error| panic!("serializing failed: {error}"))
    }

    #[test]
    fn plain_text_edits_carry_their_escaped_body_as_html() {
        let edits = [
            ("m.text", MessageType::text_plain("old")),
            ("m.notice", MessageType::notice_plain("old")),
            ("m.emote", MessageType::emote_plain("old")),
        ];
        for (msgtype_name, msgtype) in edits {
            let event = sent_edit(&msgtype, None, &[]);

            assert_eq!(event["msgtype"], msgtype_name);
            assert_eq!(event["body"], "* 1 < 2\nnew");
            assert_eq!(event["format"], "org.matrix.custom.html");
            assert_eq!(event["formatted_body"], "* 1 &lt; 2<br/>new");
            let new_content = &event["m.new_content"];
            assert_eq!(new_content["body"], "1 < 2\nnew");
            assert_eq!(new_content["formatted_body"], "1 &lt; 2<br/>new");
        }
    }

    #[test]
    fn formatted_edits_keep_their_html() {
        let msgtype = MessageType::text_plain("old");

        let event = sent_edit(&msgtype, Some("<b>new</b>".to_owned()), &[]);

        assert_eq!(event["formatted_body"], "* <b>new</b>");
        assert_eq!(event["m.new_content"]["formatted_body"], "<b>new</b>");
    }

    #[test]
    fn edits_without_mentions_say_so_on_both_levels() {
        let event = sent_edit(&MessageType::text_plain("old"), None, &[]);

        assert_eq!(event["m.mentions"], serde_json::json!({}));
        assert_eq!(event["m.new_content"]["m.mentions"], serde_json::json!({}));
    }

    #[test]
    fn edits_keep_their_mentions() {
        let event = sent_edit(
            &MessageType::text_plain("old"),
            None,
            &["@bob:localhost".to_owned()],
        );

        let bob = serde_json::json!({ "user_ids": ["@bob:localhost"] });
        assert_eq!(event["m.mentions"], bob);
        assert_eq!(event["m.new_content"]["m.mentions"], bob);
    }

    /// The edit the SDK builds of an original mentioning `original_mentions`.
    async fn edit_of_message_mentioning(
        original_mentions: &[&str],
        new_mentions: &[&str],
    ) -> serde_json::Value {
        let original = serde_json::json!({
            "type": "m.room.message",
            "sender": crate::client::testing::homeserver::OWN_USER_ID,
            "event_id": "$original",
            "origin_server_ts": 1,
            "content": {
                "msgtype": "m.text",
                "body": "old",
                "m.mentions": { "user_ids": original_mentions },
            },
        });
        let (client, _) = routed_client(ROOM_ID, move |line| {
            line.contains("/event/")
                .then(|| Route::ok(original.clone()))
        })
        .await;
        let Some(room) = matrix_sdk::ruma::RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the room is not known");
        };
        let new_mentions: Vec<String> = new_mentions.iter().map(|id| (*id).to_owned()).collect();
        let msgtype = MessageType::text_plain("old");
        let Ok(content) = edited_content_for_message_type(&msgtype, "new", None, &new_mentions)
        else {
            panic!("expected a room message edit");
        };
        let event_id = matrix_sdk::ruma::owned_event_id!("$original");
        match room.make_edit_event(&event_id, content).await {
            Ok(event) => serde_json::to_value(event)
                .unwrap_or_else(|error| panic!("serializing failed: {error}")),
            Err(error) => panic!("building the edit failed: {error}"),
        }
    }

    const ALICE: &str = "@alice:localhost";
    const BOB: &str = "@bob:localhost";

    #[tokio::test]
    async fn an_edit_notifies_only_who_it_newly_mentions() {
        let event = edit_of_message_mentioning(&[ALICE], &[ALICE, BOB]).await;

        assert_eq!(
            event["m.mentions"],
            serde_json::json!({ "user_ids": [BOB] })
        );
        assert_eq!(
            event["m.new_content"]["m.mentions"],
            serde_json::json!({ "user_ids": [ALICE, BOB] })
        );
    }

    #[tokio::test]
    async fn an_edit_of_the_text_alone_notifies_nobody_again() {
        let event = edit_of_message_mentioning(&[ALICE], &[ALICE]).await;

        assert_eq!(event["m.mentions"], serde_json::json!({}));
        assert_eq!(
            event["m.new_content"]["m.mentions"],
            serde_json::json!({ "user_ids": [ALICE] })
        );
    }

    #[test]
    fn caption_edits_without_mentions_say_so() {
        let Ok(EditedContent::MediaCaption { mentions, .. }) =
            edited_content_for_message_type(&file_message(), "caption", None, &[])
        else {
            panic!("expected a caption edit");
        };
        assert!(says_nobody_is_mentioned(mentions));
    }

    #[test]
    fn messages_without_mentions_say_so() {
        for is_emote in [false, true] {
            let content = build_message_content(OutgoingText {
                is_emote,
                ..OutgoingText::plain("hi")
            });

            let event = serde_json::to_value(content)
                .unwrap_or_else(|error| panic!("serializing failed: {error}"));
            assert_eq!(event["m.mentions"], serde_json::json!({}));
        }
    }

    #[test]
    fn unparsable_mentions_leave_the_mentions_empty() {
        let content = build_message_content(OutgoingText {
            mentions: vec!["not a user id".to_owned()],
            ..OutgoingText::plain("hi")
        });

        assert!(says_nobody_is_mentioned(content.mentions));
    }

    #[tokio::test]
    async fn attachments_without_mentions_say_so() {
        use matrix_sdk::send_queue::RoomSendQueueUpdate;

        let (client, requests) = routed_client(ROOM_ID, |line| {
            line.contains("/send/m.room.message/")
                .then(|| Route::ok(serde_json::json!({ "event_id": "$sent" })))
        })
        .await;
        let Some(room) = matrix_sdk::ruma::RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the room is not known");
        };
        let (_, mut updates) = match room.send_queue().subscribe().await {
            Ok(subscription) => subscription,
            Err(error) => panic!("subscribing failed: {error}"),
        };
        let recipe = UploadRecipe {
            file_name: "a.txt".to_owned(),
            mime_type: mime::TEXT_PLAIN,
            info: AttachmentKind::File(BaseFileInfo { size: None }),
            caption: None,
            thread_root: None,
            in_reply_to: None,
            latest_event_id: None,
            source: RetrySource::Memory(Arc::new(b"a".to_vec())),
        };

        if let Err(error) = send_tracked_attachment(&room, recipe, b"a".to_vec(), "sending").await {
            panic!("queueing failed: {}", error.message);
        }
        loop {
            match updates.recv().await {
                Ok(RoomSendQueueUpdate::SentEvent { .. }) => break,
                Ok(_) => {}
                Err(error) => panic!("the send queue stopped: {error}"),
            }
        }

        let Some(event) = requests.json_body("/send/m.room.message/") else {
            panic!("no message was sent");
        };
        assert_eq!(event["msgtype"], "m.file");
        assert_eq!(event["m.mentions"], serde_json::json!({}));
    }

    #[test]
    fn notice_edit_keeps_notice_msgtype() {
        let msgtype = MessageType::Notice(NoticeMessageEventContent::plain("old"));
        let Ok(EditedContent::RoomMessage(content)) =
            edited_content_for_message_type(&msgtype, "new", None, &[])
        else {
            panic!("expected a room message edit");
        };
        assert!(matches!(content.msgtype, MessageType::Notice(notice) if notice.body == "new"));
    }

    #[test]
    fn file_edit_replaces_only_the_caption() {
        let Ok(EditedContent::MediaCaption { caption, .. }) =
            edited_content_for_message_type(&file_message(), "Q3 numbers", None, &[])
        else {
            panic!("expected a caption edit");
        };
        assert_eq!(caption.as_deref(), Some("Q3 numbers"));
    }

    #[test]
    fn a_streamed_video_says_what_the_send_queue_would_have_said() -> HubResult<()> {
        let recipe = UploadRecipe {
            file_name: "clip.mp4".to_owned(),
            mime_type: "video/mp4"
                .parse()
                .unwrap_or(mime::APPLICATION_OCTET_STREAM),
            info: AttachmentKind::Video(
                BaseVideoInfo {
                    duration: Some(Duration::from_millis(1500)),
                    width: UInt::new(640),
                    height: UInt::new(360),
                    size: UInt::new(1000),
                    blurhash: Some("LKO2".to_owned()),
                },
                None,
            ),
            caption: Some("Look".to_owned()),
            thread_root: Some(matrix_sdk::ruma::owned_event_id!("$root")),
            in_reply_to: None,
            latest_event_id: Some(matrix_sdk::ruma::owned_event_id!("$latest")),
            source: RetrySource::Memory(Arc::new(Vec::new())),
        };
        let uri = matrix_sdk::ruma::owned_mxc_uri!("mxc://localhost/clip");
        let raw = streamed_message_content(&recipe, MediaSource::Plain(uri), None)?;
        let content: serde_json::Value = match raw.deserialize_as() {
            Ok(content) => content,
            Err(error) => panic!("the content is no JSON: {error:?}"),
        };
        assert_eq!(
            content,
            serde_json::json!({
                "msgtype": "m.video",
                "body": "Look",
                "filename": "clip.mp4",
                "url": "mxc://localhost/clip",
                "info": {
                    "mimetype": "video/mp4",
                    "size": 1000,
                    "w": 640,
                    "h": 360,
                    "duration": 1500,
                    "xyz.amorgan.blurhash": "LKO2",
                },
                "m.mentions": {},
                "m.relates_to": {
                    "rel_type": "m.thread",
                    "event_id": "$root",
                    "is_falling_back": true,
                    "m.in_reply_to": { "event_id": "$latest" },
                },
            })
        );
        Ok(())
    }

    #[test]
    fn empty_media_caption_removes_it() {
        let Ok(EditedContent::MediaCaption {
            caption,
            formatted_caption,
            ..
        }) = edited_content_for_message_type(&file_message(), "", Some("<b>x</b>".into()), &[])
        else {
            panic!("expected a caption edit");
        };
        assert!(caption.is_none());
        assert!(formatted_caption.is_none());
    }

    #[test]
    fn empty_text_edit_is_rejected() {
        let msgtype = MessageType::text_plain("old");
        assert!(edited_content_for_message_type(&msgtype, "", None, &[]).is_err());
    }

    #[test]
    fn forwarded_text_drops_mentions_and_relations() {
        let mut original = RoomMessageEventContent::text_html("hi @bob", "<b>hi</b> @bob");
        original.mentions = Some(Mentions::with_user_ids([matrix_sdk::ruma::owned_user_id!(
            "@bob:localhost"
        )]));
        let Some(forwarded) = forwarded_message_content(&original.msgtype) else {
            panic!("expected text to be forwardable");
        };
        assert!(says_nobody_is_mentioned(forwarded.mentions));
        assert!(forwarded.relates_to.is_none());
        assert!(matches!(
            forwarded.msgtype,
            MessageType::Text(text)
                if text.formatted.as_ref().is_some_and(|f| f.body == "<b>hi</b> @bob")
        ));
    }

    #[test]
    fn forwarded_media_keeps_its_source() {
        let Some(forwarded) = forwarded_message_content(&file_message()) else {
            panic!("expected a file to be forwardable");
        };
        assert!(matches!(
            forwarded.msgtype,
            MessageType::File(file)
                if matches!(&file.source, MediaSource::Plain(uri) if uri == "mxc://localhost/file")
        ));
    }

    #[test]
    fn verification_requests_are_not_forwardable() {
        let request = MessageType::VerificationRequest(
            matrix_sdk::ruma::events::room::message::KeyVerificationRequestEventContent::new(
                "verify".to_owned(),
                vec![],
                matrix_sdk::ruma::owned_device_id!("DEVICE"),
                matrix_sdk::ruma::owned_user_id!("@bob:localhost"),
            ),
        );
        assert!(forwarded_message_content(&request).is_none());
    }

    #[test]
    fn forwarded_messages_are_sorted_by_timestamp() {
        let at = |millis: u32| MilliSecondsSinceUnixEpoch(UInt::from(millis));
        let ordered = in_chronological_order(vec![(at(30), "c"), (at(10), "a"), (at(20), "b")]);
        assert_eq!(ordered, ["a", "b", "c"]);
    }

    #[test]
    fn voice_messages_are_not_editable() {
        let mut voice = AudioMessageEventContent::plain(
            "voice.ogg".to_owned(),
            owned_mxc_uri!("mxc://localhost/voice"),
        );
        voice.voice = Some(UnstableVoiceContentBlock::new());
        assert!(!message_type_supports_edit(&MessageType::Audio(voice)));
    }

    fn sync_event(
        content: serde_json::Value,
        event_type: &str,
    ) -> serde_json::Result<Raw<AnySyncTimelineEvent>> {
        serde_json::value::to_raw_value(&serde_json::json!({
                "type": event_type,
                "event_id": "$history:localhost",
                "sender": "@me:localhost",
                "origin_server_ts": 1,
                "content": content,
        }))
        .map(Raw::from_json)
    }

    #[test]
    fn a_fetched_message_keeps_its_type_for_the_edit() -> Result<(), Box<dyn std::error::Error>> {
        let notice = sync_event(
            serde_json::json!({"msgtype": "m.notice", "body": "old"}),
            "m.room.message",
        )?;
        let msgtype = message_type_of(&notice).map_err(|error| error.message)?;
        assert!(matches!(msgtype, MessageType::Notice(_)));

        let edit = edited_content_for_message_type(&msgtype, "new", None, &[])
            .map_err(|error| error.message)?;
        let EditedContent::RoomMessage(content) = edit else {
            panic!("a notice is edited as a room message");
        };
        assert!(matches!(content.msgtype, MessageType::Notice(_)));
        Ok(())
    }

    #[test]
    fn a_fetched_non_message_cannot_be_edited() -> serde_json::Result<()> {
        let reaction = sync_event(
            serde_json::json!({"m.relates_to": {
                "rel_type": "m.annotation",
                "event_id": "$target:localhost",
                "key": "👍",
            }}),
            "m.reaction",
        )?;
        assert!(message_type_of(&reaction).is_err());
        Ok(())
    }
}
