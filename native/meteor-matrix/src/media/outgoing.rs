//! What a command to send media makes of it: everything is checked, and the
//! bytes are in the outbox, before the send queue hears of it.

use super::{
    Media,
    blurhash::compute_image_blurhash,
    outbox::{
        LARGE_FILE_BYTES, Recipe, SourceFile, StagedThumbnail, local_file_uri, local_thumbnail_uri,
    },
    outgoing_image::{
        EncodedImage, IMAGE_SIGNATURE_LENGTH, MAX_IMAGE_INPUT_BYTES, OutgoingImage, file_name_for,
        metadata_not_removable, preparation_slot, prepare_outgoing_image, starts_like_an_image,
    },
    video_metadata::{Blank, find_video_metadata},
};
use meteor_dto::{ErrorCode, HubError};
use meteor_net::SendOptions;
use meteor_rules::spoilers::{MSC4193_SPOILER_KEY, MSC4193_SPOILER_REASON_KEY};
use ruma::{
    OwnedRoomId, OwnedTransactionId,
    api::{
        Metadata,
        client::{authenticated_media::get_media_config as authenticated, media::get_media_config},
    },
};
use serde_json::{Map, Value, json};
use std::{
    fs::File,
    io::{Read, Seek},
    path::{Path, PathBuf},
};

const MIMETYPE_FALLBACK: &str = "application/octet-stream";

/// Where the bytes of an attachment come from. Media that already sits in a
/// file is read here rather than passed as a command payload, which Dart would
/// copy on the UI thread twice and keep alive until the send returned.
pub enum AttachmentBytes {
    File(PathBuf),
    Memory(Vec<u8>),
}

/// An attachment whose size is known and whose bytes all belong to that size,
/// even if the path it came from is replaced in the meantime.
enum OpenedAttachment {
    File(File),
    Memory(Vec<u8>),
}

fn access_failure(file_name: &str, error: &std::io::Error) -> HubError {
    HubError::new(
        ErrorCode::Unknown,
        format!("Could not access {file_name}: {error}"),
    )
}

pub(super) fn file_changed() -> HubError {
    HubError::invalid("The selected file changed before it could be sent")
}

fn video_metadata_not_removable() -> HubError {
    HubError::new(
        ErrorCode::MetadataNotRemovable,
        "Could not remove the metadata of this video",
    )
}

fn is_empty() -> HubError {
    HubError::invalid("Cannot send an empty file")
}

/// Opens the file once so that the size checked against the upload limit and
/// the bytes read later belong to the same file, even if the path is replaced.
fn open_attachment_file(path: &Path, file_name: &str) -> Result<(File, u64), HubError> {
    let file = File::open(path).map_err(|error| access_failure(file_name, &error))?;
    let metadata = file
        .metadata()
        .map_err(|error| access_failure(file_name, &error))?;
    if !metadata.is_file() {
        return Err(HubError::invalid("The selected attachment is not a file"));
    }
    Ok((file, metadata.len()))
}

impl OpenedAttachment {
    fn open(source: AttachmentBytes, file_name: &str) -> Result<(Self, u64), HubError> {
        match source {
            AttachmentBytes::Memory(bytes) => {
                let size = bytes.len() as u64;
                Ok((Self::Memory(bytes), size))
            }
            AttachmentBytes::File(path) => {
                let (file, size) = open_attachment_file(&path, file_name)?;
                Ok((Self::File(file), size))
            }
        }
    }

    /// Looks at the first bytes only, and leaves a file where it was.
    fn starts_like_an_image(&mut self, file_name: &str) -> Result<bool, HubError> {
        let file = match self {
            Self::File(file) => file,
            Self::Memory(bytes) => return Ok(starts_like_an_image(bytes)),
        };
        let mut head = Vec::new();
        let read = (&*file).take(IMAGE_SIGNATURE_LENGTH).read_to_end(&mut head);
        read.map_err(|error| access_failure(file_name, &error))?;
        file.rewind()
            .map_err(|error| access_failure(file_name, &error))?;
        Ok(starts_like_an_image(&head))
    }

    /// Reads at most one byte past the checked size, so a file that grew after
    /// the check is refused instead of being loaded whole.
    async fn read(self, size: u64, file_name: &str) -> Result<Vec<u8>, HubError> {
        let file = match self {
            Self::File(file) => file,
            Self::Memory(bytes) => return Ok(bytes),
        };
        let read = tokio::task::spawn_blocking(move || {
            let mut bytes = Vec::with_capacity(size as usize);
            file.take(size + 1).read_to_end(&mut bytes).map(|_| bytes)
        });
        let bytes = read
            .await
            .map_err(|error| HubError::new(ErrorCode::Unknown, error.to_string()))?
            .map_err(|error| access_failure(file_name, &error))?;
        if bytes.len() as u64 != size {
            return Err(file_changed());
        }
        Ok(bytes)
    }
}

/// What the app says about an image it sends.
pub struct ImageAttachment {
    pub file_name: String,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
    pub caption: Option<String>,
    /// Sends the file as it is instead of a compressed copy without metadata.
    pub send_original: bool,
    /// Hides it behind a spoiler, with this reason if it has one.
    pub spoiler: Option<Option<String>>,
}

/// What the app says about a file it sends.
pub struct FileAttachment {
    pub file_name: String,
    pub mime_type: String,
    pub path: PathBuf,
    /// What the app showed for it.
    pub size: u64,
    pub caption: Option<String>,
    /// A copy the app made, such as a file shared from another app, which it
    /// deletes once the message is queued.
    pub is_temporary: bool,
}

/// A JPEG or PNG still frame the platform took from a video.
#[derive(Clone)]
pub struct VideoThumbnailFile {
    pub path: PathBuf,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
}

/// Whether a video goes out with its metadata, such as where it was recorded.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeepMetadata {
    /// A video whose metadata cannot be removed is refused, so that the user
    /// can decide.
    Never,
    /// For a sender nobody can ask: a video whose metadata cannot be removed
    /// goes as it is.
    WhenNotRemovable,
    Always,
}

/// What the app says about a video it sends.
pub struct VideoAttachment {
    pub file: FileAttachment,
    pub width: u32,
    pub height: u32,
    pub duration_millis: Option<u64>,
    pub thumbnail: Option<VideoThumbnailFile>,
    pub keep_metadata: KeepMetadata,
}

/// A picture the platform made ready to send: scaled down, with its size
/// read and a smaller copy made, so that nothing here decodes it.
pub struct PictureAttachment {
    pub file: FileAttachment,
    pub width: u32,
    pub height: u32,
    pub is_animated: bool,
    pub thumbnail: VideoThumbnailFile,
}

/// What the app says about a voice message it sends.
pub struct VoiceAttachment {
    pub file_name: String,
    pub mime_type: String,
    pub path: PathBuf,
    pub duration_millis: u32,
}

/// What a message says of the thumbnail that goes with it.
struct ThumbnailInfo {
    bytes: Vec<u8>,
    mime_type: String,
    width: u32,
    height: u32,
}

impl From<EncodedImage> for ThumbnailInfo {
    fn from(image: EncodedImage) -> Self {
        Self {
            bytes: image.bytes,
            mime_type: image.mime_type.essence_str().to_owned(),
            width: image.width,
            height: image.height,
        }
    }
}

/// What the message of an attachment will say.
struct MessageShape<'a> {
    /// Goes by the type of the file, unless a large file says what it is.
    msgtype: &'a str,
    file_name: &'a str,
    /// Sent as the event's body, with the file name moved to `filename`.
    caption: Option<&'a str>,
    /// Streamed files always name themselves.
    always_named: bool,
    info: Map<String, Value>,
    extra: Map<String, Value>,
}

impl MessageShape<'_> {
    fn content(mut self, id: &str, thumbnail: Option<&ThumbnailInfo>) -> Value {
        if let Some(thumbnail) = thumbnail {
            self.info
                .insert("thumbnail_url".into(), json!(local_thumbnail_uri(id)));
            self.info.insert(
                "thumbnail_info".into(),
                json!({
                    "mimetype": thumbnail.mime_type,
                    "size": thumbnail.bytes.len(),
                    "w": thumbnail.width,
                    "h": thumbnail.height,
                }),
            );
        }
        let mut content = json!({
            "msgtype": self.msgtype,
            "body": self.caption.unwrap_or(self.file_name),
            "url": local_file_uri(id),
            "info": self.info,
        });
        if self.caption.is_some() || self.always_named {
            content["filename"] = self.file_name.into();
        }
        if let Some(fields) = content.as_object_mut() {
            fields.extend(self.extra);
        }
        content
    }
}

/// What the file's type makes of a message.
fn msgtype_of(mime_type: &str) -> &'static str {
    match mime_type.split('/').next() {
        Some("image") => "m.image",
        Some("audio") => "m.audio",
        Some("video") => "m.video",
        _ => "m.file",
    }
}

fn positive(value: u32) -> Option<u32> {
    (value > 0).then_some(value)
}

fn insert_some(info: &mut Map<String, Value>, key: &str, value: Option<impl Into<Value>>) {
    if let Some(value) = value {
        info.insert(key.to_owned(), value.into());
    }
}

fn mime_or_fallback(mime_type: &str) -> String {
    mime_type.parse::<mime::Mime>().map_or_else(
        |_| MIMETYPE_FALLBACK.to_owned(),
        |mime| mime.essence_str().to_owned(),
    )
}

/// The small picture the platform made, with its blurhash. One that cannot
/// be read is left out.
async fn platform_thumbnail(
    thumbnail: VideoThumbnailFile,
) -> (Option<ThumbnailInfo>, Option<String>) {
    match tokio::fs::read(&thumbnail.path).await {
        Ok(bytes) if !bytes.is_empty() => {
            let (bytes, blurhash) = compute_image_blurhash(bytes).await;
            let mime_type = thumbnail.mime_type.parse().unwrap_or(mime::IMAGE_JPEG);
            let thumbnail = ThumbnailInfo {
                bytes,
                mime_type: mime_type.essence_str().to_owned(),
                width: thumbnail.width,
                height: thumbnail.height,
            };
            (Some(thumbnail), blurhash)
        }
        _ => (None, None),
    }
}

/// Where the staged attachment goes, for its recipe.
pub struct Destination {
    pub room_id: OwnedRoomId,
    pub message_transaction: OwnedTransactionId,
}

/// Bytes on their way into the outbox.
enum StagedFile {
    Bytes(Vec<u8>),
    Copied(File),
    InPlace(SourceFile),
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

/// What a message becomes in the end, given what stays the same for all kinds.
struct Prepared<'a> {
    destination: Destination,
    file_name: String,
    mime_type: String,
    size: u64,
    file: StagedFile,
    blanks: Vec<Blank>,
    thumbnail: Option<ThumbnailInfo>,
    shape: MessageShape<'a>,
    /// Adds the relation and mentions of the message.
    frame: Value,
}

impl Media {
    async fn max_upload_size(&self) -> Option<u64> {
        let fetched = self
            .inner
            .max_upload_size
            .get_or_try_init(|| async {
                let net = &self.inner.net;
                let versions = net.supported_versions().await?;
                let size = if authenticated::v1::Request::PATH_BUILDER.is_supported(&versions) {
                    let request = authenticated::v1::Request::new();
                    net.send_with(request, SendOptions::default())
                        .await?
                        .upload_size
                } else {
                    #[allow(deprecated)]
                    let request = get_media_config::v3::Request::new();
                    net.send_with(request, SendOptions::default())
                        .await?
                        .upload_size
                };
                Ok::<u64, meteor_net::NetError>(size.into())
            })
            .await;
        fetched.ok().copied()
    }

    /// A limit that can't be fetched (e.g. offline) is no reason to refuse: the
    /// server checks it again when the upload gets there.
    pub(super) async fn ensure_within_upload_limit(&self, size: u64) -> Result<(), HubError> {
        match self.max_upload_size().await {
            Some(limit) if size > limit => Err(HubError::new(
                ErrorCode::TooLarge,
                format!(
                    "File exceeds the homeserver upload limit ({})",
                    format_file_size(limit)
                ),
            )),
            _ => Ok(()),
        }
    }

    async fn ensure_sendable(&self, size: u64, expected: Option<u64>) -> Result<(), HubError> {
        if size == 0 {
            return Err(is_empty());
        }
        if expected.is_some_and(|expected| expected != size) {
            return Err(file_changed());
        }
        self.ensure_within_upload_limit(size).await
    }

    /// An image passes two limits. What this device can process comes first,
    /// from the cheapest check to the dearest, and bounds what gets read into
    /// memory: the size of the file, then its signature, then, in
    /// [`prepare_outgoing_image`], its pixels and the memory they decode to.
    /// The homeserver's limit comes last and goes by what is actually
    /// uploaded, since a photo too large to send may well fit once compressed.
    /// Only what will go out as it is gets held to that limit before it is
    /// read.
    async fn load_outgoing_image(
        &self,
        source: AttachmentBytes,
        file_name: &str,
        send_original: bool,
    ) -> Result<OutgoingImage, HubError> {
        let (mut opened, size) = OpenedAttachment::open(source, file_name)?;
        if size == 0 {
            return Err(is_empty());
        }
        let can_process =
            size <= MAX_IMAGE_INPUT_BYTES && opened.starts_like_an_image(file_name)?;
        if send_original || !can_process {
            self.ensure_within_upload_limit(size).await?;
        }
        if !can_process && !send_original {
            return Err(metadata_not_removable());
        }
        let slot = preparation_slot().await;
        let bytes = opened.read(size, file_name).await?;
        let image = if can_process {
            let prepared = prepare_outgoing_image(bytes, send_original).await;
            if prepared.is_err() {
                // Offering to send the original makes no sense for one that
                // cannot go.
                self.ensure_within_upload_limit(size).await?;
            }
            prepared?
        } else {
            OutgoingImage::untouched(bytes)
        };
        drop(slot);
        self.ensure_within_upload_limit(image.bytes.len() as u64)
            .await?;
        if let Some(thumbnail) = &image.thumbnail {
            self.ensure_within_upload_limit(thumbnail.bytes.len() as u64)
                .await?;
        }
        Ok(image)
    }

    async fn stage(&self, prepared: Prepared<'_>) -> Result<Recipe, HubError> {
        let Prepared {
            destination,
            file_name,
            mime_type,
            size,
            file,
            blanks,
            thumbnail,
            shape,
            frame,
        } = prepared;
        let id = destination.message_transaction.to_string();
        let mut message = shape.content(&id, thumbnail.as_ref());
        if let (Some(message), Value::Object(frame)) = (message.as_object_mut(), frame) {
            message.extend(frame);
        }
        let (source, bytes, copied) = match file {
            StagedFile::Bytes(bytes) => (None, Some(bytes), None),
            StagedFile::Copied(file) => (None, None, Some(file)),
            StagedFile::InPlace(source) => (Some(source), None, None),
        };
        let recipe = Recipe {
            id: id.clone(),
            room_id: destination.room_id,
            message_transaction: destination.message_transaction,
            file_name,
            size,
            mime_type,
            source,
            blanks,
            thumbnail: thumbnail.as_ref().map(|thumbnail| StagedThumbnail {
                size: thumbnail.bytes.len() as u64,
                mime_type: thumbnail.mime_type.clone(),
            }),
            message,
        };
        let media = self.clone();
        let written = recipe.clone();
        let stored = self
            .blocking(move || {
                let outbox = &media.inner.outbox;
                let store = || -> Result<(), HubError> {
                    let local = |error: std::io::Error| {
                        HubError::new(
                            ErrorCode::Unknown,
                            format!("Could not keep the file: {error}"),
                        )
                    };
                    outbox.create(&id).map_err(local)?;
                    if let Some(bytes) = &bytes {
                        outbox.store_file(&id, bytes).map_err(local)?;
                    }
                    if let Some(file) = &copied
                        && !outbox.copy_file(&id, file, written.size).map_err(local)?
                    {
                        return Err(file_changed());
                    }
                    if let Some(thumbnail) = &thumbnail {
                        outbox
                            .store_thumbnail(&id, &thumbnail.bytes)
                            .map_err(local)?;
                    }
                    outbox.write_recipe(&written).map_err(local)
                };
                let stored = store();
                if stored.is_err() {
                    outbox.remove(&id);
                }
                stored
            })
            .await?;
        stored?;
        Ok(recipe)
    }

    /// Stages an image. `frame` holds what its place in the room adds to the
    /// message.
    pub async fn stage_image(
        &self,
        destination: Destination,
        image: ImageAttachment,
        source: AttachmentBytes,
        frame: Value,
    ) -> Result<Recipe, HubError> {
        let OutgoingImage {
            bytes,
            reencoded_as,
            dimensions,
            blurhash,
            is_animated,
            thumbnail,
            ..
        } = self
            .load_outgoing_image(source, &image.file_name, image.send_original)
            .await?;
        let (width, height) = dimensions.unwrap_or((image.width, image.height));
        let (file_name, mime_type) = match reencoded_as {
            Some(mime_type) => (
                file_name_for(&image.file_name, &mime_type),
                mime_type.essence_str().to_owned(),
            ),
            None => {
                let parsed = image.mime_type.parse().unwrap_or(mime::IMAGE_JPEG);
                (image.file_name, parsed.essence_str().to_owned())
            }
        };
        let size = bytes.len() as u64;
        let mut info = Map::new();
        info.insert("mimetype".into(), mime_type.clone().into());
        info.insert("size".into(), size.into());
        insert_some(&mut info, "w", positive(width).filter(|_| height > 0));
        insert_some(&mut info, "h", positive(height).filter(|_| width > 0));
        let mut extra = Map::new();
        match &image.spoiler {
            Some(reason) => {
                extra.insert(MSC4193_SPOILER_KEY.into(), true.into());
                insert_some(&mut extra, MSC4193_SPOILER_REASON_KEY, reason.clone());
            }
            // It would show the image through the spoiler.
            None => {
                insert_some(&mut info, "xyz.amorgan.blurhash", blurhash);
                insert_some(&mut info, "org.matrix.msc4230.is_animated", is_animated);
            }
        }
        let shape = MessageShape {
            msgtype: msgtype_of(&mime_type),
            file_name: &file_name,
            caption: image.caption.as_deref(),
            always_named: image.spoiler.is_some(),
            info,
            extra,
        };
        self.stage(Prepared {
            destination,
            file_name: file_name.clone(),
            mime_type: mime_type.clone(),
            size,
            file: StagedFile::Bytes(bytes),
            blanks: Vec::new(),
            thumbnail: thumbnail.map(ThumbnailInfo::from),
            shape,
            frame,
        })
        .await
    }

    /// Checks a picked file, and says how its bytes go into the outbox.
    async fn staged_file(&self, file: &FileAttachment) -> Result<StagedFile, HubError> {
        Ok(self.opened_staged_file(file).await?.0)
    }

    /// Like [`Self::staged_file`], along with the file it checked, whose
    /// bytes are what goes out unless it changes.
    async fn opened_staged_file(
        &self,
        file: &FileAttachment,
    ) -> Result<(StagedFile, File), HubError> {
        let failure = |error: std::io::Error| access_failure(&file.file_name, &error);
        let (opened, found_size) = open_attachment_file(&file.path, &file.file_name)?;
        self.ensure_sendable(found_size, Some(file.size)).await?;
        let staged = if file.size < LARGE_FILE_BYTES || file.is_temporary {
            StagedFile::Copied(opened.try_clone().map_err(failure)?)
        } else {
            StagedFile::InPlace(SourceFile::inspect(&file.path).map_err(failure)?)
        };
        Ok((staged, opened))
    }

    /// What of a video is left out for its metadata to go. The file is read
    /// from its start again afterwards.
    async fn video_blanks(
        &self,
        file: File,
        attachment: &FileAttachment,
        keep_metadata: KeepMetadata,
    ) -> Result<Vec<Blank>, HubError> {
        if keep_metadata == KeepMetadata::Always {
            return Ok(Vec::new());
        }
        let size = attachment.size;
        let (found, rewound) = self
            .blocking(move || {
                let mut file = &file;
                let found = find_video_metadata(&mut file, size);
                (found, file.rewind())
            })
            .await?;
        rewound.map_err(|error| access_failure(&attachment.file_name, &error))?;
        match found {
            Some(blanks) => Ok(blanks),
            None if keep_metadata == KeepMetadata::WhenNotRemovable => Ok(Vec::new()),
            None => Err(video_metadata_not_removable()),
        }
    }

    /// Stages a file.
    pub async fn stage_file(
        &self,
        destination: Destination,
        file: FileAttachment,
        frame: Value,
    ) -> Result<Recipe, HubError> {
        self.stage_file_as(destination, file, frame, None).await
    }

    /// Stages a file for a message that says no more of it than that it is a
    /// file, whatever its type: a picture nothing could make a smaller copy
    /// of, which a chat should not try to show in place either.
    pub async fn stage_document(
        &self,
        destination: Destination,
        file: FileAttachment,
        frame: Value,
    ) -> Result<Recipe, HubError> {
        self.stage_file_as(destination, file, frame, Some("m.file"))
            .await
    }

    async fn stage_file_as(
        &self,
        destination: Destination,
        file: FileAttachment,
        frame: Value,
        msgtype: Option<&str>,
    ) -> Result<Recipe, HubError> {
        let staged = self.staged_file(&file).await?;
        let mime_type = mime_or_fallback(&file.mime_type);
        let is_large = file.size >= LARGE_FILE_BYTES;
        let mut info = Map::new();
        info.insert("mimetype".into(), mime_type.clone().into());
        info.insert("size".into(), file.size.into());
        let shape = MessageShape {
            msgtype: match msgtype {
                Some(msgtype) => msgtype,
                None if is_large => "m.file",
                None => msgtype_of(&mime_type),
            },
            file_name: &file.file_name,
            caption: file.caption.as_deref(),
            always_named: is_large,
            info,
            extra: Map::new(),
        };
        self.stage(Prepared {
            destination,
            file_name: file.file_name.clone(),
            mime_type,
            size: file.size,
            file: staged,
            blanks: Vec::new(),
            thumbnail: None,
            shape,
            frame,
        })
        .await
    }

    /// Stages a picture as the platform made it. Its file is copied or read
    /// in place like any other, and only the small copy is ever decoded, for
    /// its blurhash.
    pub async fn stage_picture(
        &self,
        destination: Destination,
        picture: PictureAttachment,
        frame: Value,
    ) -> Result<Recipe, HubError> {
        let (thumbnail, blurhash) = platform_thumbnail(picture.thumbnail).await;
        let file = picture.file;
        let staged = self.staged_file(&file).await?;
        let mime_type = mime_or_fallback(&file.mime_type);
        let mut info = Map::new();
        info.insert("mimetype".into(), mime_type.clone().into());
        info.insert("size".into(), file.size.into());
        insert_some(&mut info, "w", positive(picture.width));
        insert_some(&mut info, "h", positive(picture.height));
        insert_some(&mut info, "xyz.amorgan.blurhash", blurhash);
        info.insert(
            "org.matrix.msc4230.is_animated".into(),
            picture.is_animated.into(),
        );
        let shape = MessageShape {
            msgtype: "m.image",
            file_name: &file.file_name,
            caption: file.caption.as_deref(),
            always_named: false,
            info,
            extra: Map::new(),
        };
        self.stage(Prepared {
            destination,
            file_name: file.file_name.clone(),
            mime_type,
            size: file.size,
            file: staged,
            blanks: Vec::new(),
            thumbnail,
            shape,
            frame,
        })
        .await
    }

    /// Stages a video with what the platform could read of it. A still frame
    /// that cannot be read leaves the video without one rather than unsent.
    pub async fn stage_video(
        &self,
        destination: Destination,
        video: VideoAttachment,
        frame: Value,
    ) -> Result<Recipe, HubError> {
        let (thumbnail, blurhash) = match video.thumbnail {
            Some(thumbnail) => platform_thumbnail(thumbnail).await,
            None => (None, None),
        };
        let file = video.file;
        let (staged, opened) = self.opened_staged_file(&file).await?;
        let blanks = self
            .video_blanks(opened, &file, video.keep_metadata)
            .await?;
        let mime_type = mime_or_fallback(&file.mime_type);
        let is_large = file.size >= LARGE_FILE_BYTES;
        let mut info = Map::new();
        info.insert("mimetype".into(), mime_type.clone().into());
        info.insert("size".into(), file.size.into());
        insert_some(&mut info, "w", positive(video.width));
        insert_some(&mut info, "h", positive(video.height));
        insert_some(&mut info, "duration", video.duration_millis);
        insert_some(&mut info, "xyz.amorgan.blurhash", blurhash);
        let shape = MessageShape {
            msgtype: if is_large {
                "m.video"
            } else {
                msgtype_of(&mime_type)
            },
            file_name: &file.file_name,
            caption: file.caption.as_deref(),
            always_named: is_large,
            info,
            extra: Map::new(),
        };
        self.stage(Prepared {
            destination,
            file_name: file.file_name.clone(),
            mime_type,
            size: file.size,
            file: staged,
            blanks,
            thumbnail,
            shape,
            frame,
        })
        .await
    }

    /// The recording is a temporary file that the app deletes once the message
    /// is queued, so it is always copied.
    pub async fn stage_voice(
        &self,
        destination: Destination,
        voice: VoiceAttachment,
        frame: Value,
    ) -> Result<Recipe, HubError> {
        let (opened, size) = open_attachment_file(&voice.path, &voice.file_name)?;
        self.ensure_sendable(size, None).await?;
        let mime_type = mime_or_fallback(&voice.mime_type);
        let mut info = Map::new();
        info.insert("mimetype".into(), mime_type.clone().into());
        info.insert("size".into(), size.into());
        info.insert("duration".into(), voice.duration_millis.into());
        let mut extra = Map::new();
        extra.insert("org.matrix.msc3245.voice".into(), json!({}));
        let shape = MessageShape {
            msgtype: msgtype_of(&mime_type),
            file_name: &voice.file_name,
            caption: None,
            always_named: false,
            info,
            extra,
        };
        self.stage(Prepared {
            destination,
            file_name: voice.file_name.clone(),
            mime_type,
            size,
            file: StagedFile::Copied(opened),
            blanks: Vec::new(),
            thumbnail: None,
            shape,
            frame,
        })
        .await
    }
}

#[cfg(test)]
#[path = "outgoing_tests.rs"]
mod tests;
