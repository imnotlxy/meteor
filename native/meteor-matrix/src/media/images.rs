//! Images for the widgets that show them: thumbnails, avatars and originals,
//! fetched once and then read from a cache of their own, which is not leased
//! out but handed over as bytes.

use super::{
    Media,
    disk_cache::{DiskCache, digest_name},
    fetch::{Attempts, Copy, decrypt_bytes, fetch_bytes_reserving, uri_of},
    memory_budget::{MemoryBudget, image_memory, shrinking_memory},
    outgoing_image::{
        DecodeBudget, MAX_DECODED_PIXELS, declares_at_most, decoded_size, decodes_within,
    },
    small_avatar::{Encoding, HELD_PER_BYTE, Smaller, side_for},
    transfers::TransferError,
};
use crate::error::OpError;
use futures_util::future::{BoxFuture, FutureExt, Shared, WeakShared};
use meteor_dto::{ErrorCode, TransferFailure};
use ruma::{OwnedMxcUri, events::room::MediaSource};
use std::{
    collections::HashMap,
    path::Path,
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};
use tokio::time::timeout;

/// What the cache keeps of what the image widgets ask for.
pub(super) const MAX_CACHE_BYTES: u64 = 400 * 1024 * 1024;
/// A larger image is fetched whenever it is shown, as a few of them would
/// push out everything else.
const MAX_CACHED_IMAGE_BYTES: usize = 20 * 1024 * 1024;

/// What a whole file shown as an image may be: more than the 50 MiB uploads
/// Synapse takes by default, so whatever such a server took shows. Larger
/// ones are saved instead, which streams them to disk.
const ORIGINAL_MAX_BYTES: u64 = 64 << 20;
/// The largest thumbnail the app asks for is 2048 pixels square, which takes
/// 16 MiB without any compression at all.
const THUMBNAIL_MAX_BYTES: u64 = 16 << 20;
/// Thumbnails are drawn at most at the size of a screen.
const THUMBNAIL_MAX_PIXELS: u64 = 4096 * 4096;

/// Where a test finds a fetched image still holding its share of memory.
pub(super) const HOLDING_A_FETCHED_IMAGE: &str = "media.image.fetched";
/// Where a test finds an attached thumbnail about to be decoded.
pub(super) const CHECKING_AN_ATTACHED_THUMBNAIL: &str = "media.image.checking";

const MESSAGE_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(20);
/// The gallery asks for originals directly, which can be many megabytes; they
/// get the same budget as audio rather than the per-step thumbnail one.
const MESSAGE_ORIGINAL_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60);

/// What one copy of an image may be: bytes as it arrives, and pixels as
/// whoever shows it decodes them.
#[derive(Clone, Copy, Debug)]
pub(super) struct CopyLimit {
    pub(super) bytes: u64,
    pub(super) pixels: u64,
}

impl CopyLimit {
    pub(super) fn admits(self, bytes: &[u8]) -> bool {
        bytes.len() as u64 <= self.bytes && declares_at_most(bytes, self.pixels)
    }
}

fn too_large_for_its_kind() -> TransferError {
    TransferError::new(
        TransferFailure::TooLarge,
        "The image is larger than its kind may be",
    )
}

/// The limits for each [`Kind`] of copy, and the memory they share.
pub(super) struct ImageLimits {
    pub(super) thumbnail: CopyLimit,
    pub(super) original: CopyLimit,
    /// Decoding a thumbnail its sender attached, to see whether it is whole.
    pub(super) check: DecodeBudget,
    pub(super) memory: &'static MemoryBudget,
    /// What the pixels of avatars being made smaller hold beside `memory`.
    pub(super) shrinking: &'static MemoryBudget,
}

impl Default for ImageLimits {
    fn default() -> Self {
        Self {
            thumbnail: CopyLimit {
                bytes: THUMBNAIL_MAX_BYTES,
                pixels: THUMBNAIL_MAX_PIXELS,
            },
            original: CopyLimit {
                bytes: ORIGINAL_MAX_BYTES,
                pixels: MAX_DECODED_PIXELS,
            },
            check: DecodeBudget {
                pixels: THUMBNAIL_MAX_PIXELS,
                bytes: THUMBNAIL_MAX_PIXELS * 4,
            },
            memory: image_memory(),
            shrinking: shrinking_memory(),
        }
    }
}

impl ImageLimits {
    fn of(&self, kind: Kind) -> CopyLimit {
        match kind {
            Kind::Thumbnail => self.thumbnail,
            Kind::Original => self.original,
        }
    }
}

/// Which limits a copy is held to.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(super) enum Kind {
    Thumbnail,
    Original,
}

type PendingCopy = BoxFuture<'static, Result<Arc<Vec<u8>>, TransferError>>;

/// Copies on their way, by name and whether the stored one was ruled out: a
/// timeline that asks for an image twice fetches it once, while nothing older
/// than a refetch stands in for it. Only those waiting keep a fetch going, so
/// that a time limit ends one wait and not the others, and the last to leave
/// ends the fetch.
#[derive(Default)]
pub(super) struct PendingImages {
    running: Mutex<HashMap<(String, Kind, bool), WeakShared<PendingCopy>>>,
}

/// Which copy of a message image to fetch.
#[derive(Clone, Copy, Debug)]
pub struct MessageImageFormat {
    pub width: u32,
    pub height: u32,
    /// Skips thumbnails altogether.
    pub original: bool,
    /// Asks the server for an animated thumbnail (MSC2705) for a timeline
    /// item that may move but is too large, or of unknown size, to download
    /// whole without a tap. It never falls back to the original: servers
    /// without support answer with a still thumbnail, and encrypted media,
    /// which the server cannot thumbnail, gets only the still thumbnail its
    /// sender attached, if any.
    pub animated: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Label {
    Original,
    Generated,
    Attached,
}

impl Label {
    fn describe(self) -> &'static str {
        match self {
            Self::Original => "original image",
            Self::Generated => "generated thumbnail",
            Self::Attached => "event thumbnail",
        }
    }
}

/// One copy of an image.
#[derive(Clone, Debug)]
pub(super) struct ImageRequest {
    source: MediaSource,
    copy: Copy,
    kind: Kind,
    /// The side to draw the copy anew at before it is kept, see
    /// [`super::small_avatar`].
    shrink: Option<u32>,
}

impl ImageRequest {
    pub(super) fn file(source: MediaSource) -> Self {
        Self::whole(source, Kind::Original)
    }

    fn whole(source: MediaSource, kind: Kind) -> Self {
        Self {
            source,
            copy: Copy::File,
            kind,
            shrink: None,
        }
    }

    fn thumbnail(source: MediaSource, width: u32, height: u32, animated: bool, kind: Kind) -> Self {
        let copy = Copy::Thumbnail {
            width: width.max(1),
            height: height.max(1),
            animated,
        };
        Self {
            source,
            copy,
            kind,
            shrink: None,
        }
    }

    fn shrunk_to(self, shrink: Option<u32>) -> Self {
        Self { shrink, ..self }
    }

    /// The source and format of the copy and the side it is kept at, in
    /// whatever order: there is one file for each, and the name is all that
    /// links them.
    fn cache_name(&self) -> Option<String> {
        let mut canonical = serde_json::to_vec(&self.source).ok()?;
        canonical.extend_from_slice(format!("{:?}", self.copy).as_bytes());
        if let Some(side) = self.shrink {
            canonical.extend_from_slice(format!("shrunk to {side}").as_bytes());
        }
        Some(digest_name(&canonical))
    }
}

/// The copies to try in turn, best first.
fn message_image_requests(
    source: MediaSource,
    thumbnail_source: Option<MediaSource>,
    format: MessageImageFormat,
) -> Vec<(Label, ImageRequest)> {
    let MessageImageFormat {
        width,
        height,
        original,
        animated,
    } = format;
    if original {
        return vec![(Label::Original, ImageRequest::file(source))];
    }
    let is_encrypted = matches!(source, MediaSource::Encrypted(_));
    // A server cannot thumbnail what it can't read, so all there is to fetch
    // for encrypted media is the whole original, which an autoplay request
    // must never download.
    let generated = (!is_encrypted).then(|| {
        let request =
            ImageRequest::thumbnail(source.clone(), width, height, animated, Kind::Thumbnail);
        (Label::Generated, request)
    });
    let attached = thumbnail_source.map(|source| {
        (
            Label::Attached,
            ImageRequest::whole(source, Kind::Thumbnail),
        )
    });
    let whole = (!animated).then(|| (Label::Original, ImageRequest::file(source)));
    // For a still image the sender's thumbnail comes first: servers ignore
    // the EXIF orientation of an original sent as it is. Only a server can
    // keep the frames of an animation.
    let thumbnails = if animated {
        [generated, attached]
    } else {
        [attached, generated]
    };
    thumbnails.into_iter().chain([whole]).flatten().collect()
}

impl Media {
    /// `Ok(None)` when no copy may be fetched, such as an autoplay request
    /// for encrypted media without an attached thumbnail. `refetch` drops
    /// stored copies first, for when the last one did not decode.
    pub async fn message_image(
        &self,
        source: MediaSource,
        thumbnail_source: Option<MediaSource>,
        format: MessageImageFormat,
        refetch: bool,
    ) -> Result<Option<Vec<u8>>, OpError> {
        let original = format.original;
        let requests = message_image_requests(source, thumbnail_source, format);
        if requests.is_empty() {
            return Ok(None);
        }
        self.first_usable_copy(requests, original, refetch)
            .await
            .map(Some)
    }

    /// An emoticon or sticker, or anything else that is addressed only by
    /// its mxc URI: the thumbnail, or else the file for servers that can't
    /// make one. `original` skips the thumbnail so animated images keep
    /// their frames.
    pub async fn mxc_image(
        &self,
        url: &str,
        width: u32,
        height: u32,
        original: bool,
        refetch: bool,
    ) -> Result<Option<Vec<u8>>, OpError> {
        self.addressed_image(url, (width, height), original, refetch, None)
            .await
    }

    /// An avatar shown `width` by `height` physical pixels large: what
    /// [`Self::mxc_image`] would fetch, kept only as a picture of about that
    /// size, see [`super::small_avatar`]. One too large to fetch even whole
    /// leaves its place to the initials.
    pub async fn avatar_image(
        &self,
        url: &str,
        width: u32,
        height: u32,
    ) -> Result<Option<Vec<u8>>, OpError> {
        let side = side_for(width, height);
        self.addressed_image(url, (side, side), false, false, Some(side))
            .await
    }

    async fn addressed_image(
        &self,
        url: &str,
        (width, height): (u32, u32),
        original: bool,
        refetch: bool,
        shrink: Option<u32>,
    ) -> Result<Option<Vec<u8>>, OpError> {
        if url.is_empty() {
            return Ok(None);
        }
        let source = MediaSource::Plain(OwnedMxcUri::from(url.to_owned()));
        let file = ImageRequest::file(source.clone()).shrunk_to(shrink);
        if original {
            return self
                .timed_copy(&file, refetch, MESSAGE_IMAGE_DOWNLOAD_TIMEOUT)
                .await
                .map(Some)
                .map_err(|error| failed_image(error.failure, error.message));
        }
        let thumbnail = ImageRequest::thumbnail(source, width, height, false, Kind::Thumbnail)
            .shrunk_to(shrink);
        if refetch {
            self.drop_stored_copy(&file).await;
        }
        match self.copy(&thumbnail, refetch).await {
            Ok(bytes) => Ok(Some(bytes)),
            Err(thumbnail_error) => self.copy(&file, false).await.map(Some).map_err(|error| {
                failed_image(
                    error.failure,
                    format!(
                        "thumbnail: {}; original: {}",
                        thumbnail_error.message, error.message
                    ),
                )
            }),
        }
    }

    async fn first_usable_copy(
        &self,
        requests: Vec<(Label, ImageRequest)>,
        original: bool,
        refetch: bool,
    ) -> Result<Vec<u8>, OpError> {
        let mut errors = Vec::new();
        let mut failure = TransferFailure::Unknown;
        let last = requests.len() - 1;
        let limit = if original {
            MESSAGE_ORIGINAL_IMAGE_DOWNLOAD_TIMEOUT
        } else {
            MESSAGE_IMAGE_DOWNLOAD_TIMEOUT
        };
        for (index, (label, request)) in requests.into_iter().enumerate() {
            match self.timed_copy(&request, refetch, limit).await {
                Ok(bytes) => {
                    let bytes = Arc::new(bytes);
                    if self.is_usable(label, index == last, &bytes).await {
                        return Ok(Arc::unwrap_or_clone(bytes));
                    }
                    failure = TransferFailure::Invalid;
                    errors.push(format!("{}: does not decode", label.describe()));
                }
                Err(error) => {
                    failure = error.failure;
                    errors.push(format!("{}: {}", label.describe(), error.message));
                }
            }
        }
        // The last attempt was the most complete copy, so its failure says
        // most.
        Err(failed_image(failure, errors.join("; ")))
    }

    /// What a sender attached is only as good as that sender, and a broken
    /// thumbnail would hide an original that is fine, so it has to decode
    /// before it stands in for what comes after it. It decodes within what a
    /// thumbnail takes, and only once that fits beside what other images
    /// hold.
    async fn is_usable(&self, label: Label, is_last: bool, bytes: &Arc<Vec<u8>>) -> bool {
        if label != Label::Attached || is_last {
            return true;
        }
        let limits = &self.inner.image_limits;
        let check = limits.check;
        let Some(size) = decoded_size(bytes, check) else {
            return false;
        };
        // Asked for at once: holding a part while waiting for the rest
        // would let two of these wait for each other.
        let reservation = limits.memory.reserve(bytes.len() as u64 + size).await;
        crate::crypto::pause::at(CHECKING_AN_ATTACHED_THUMBNAIL).await;
        let bytes = Arc::clone(bytes);
        self.inner
            .tasks
            .run_blocking(move || {
                let _reservation = reservation;
                decodes_within(&bytes, check)
            })
            .await
            .unwrap_or(false)
    }

    async fn timed_copy(
        &self,
        request: &ImageRequest,
        refetch: bool,
        limit: Duration,
    ) -> Result<Vec<u8>, TransferError> {
        timeout(limit, self.copy(request, refetch))
            .await
            .map_err(|_| TransferError::new(TransferFailure::Timeout, "timed out"))?
    }

    async fn drop_stored_copy(&self, request: &ImageRequest) {
        let Some(name) = request.cache_name() else {
            return;
        };
        let cache = self.inner.images.clone();
        let _ = self
            .inner
            .tasks
            .run_blocking(move || cache.remove(&name))
            .await;
    }

    async fn copy(&self, request: &ImageRequest, refetch: bool) -> Result<Vec<u8>, TransferError> {
        let name = request.cache_name().ok_or_else(|| {
            TransferError::new(TransferFailure::NotFound, "Invalid media address")
        })?;
        let pending = self.pending_copy(request, name, refetch);
        pending.await.map(Arc::unwrap_or_clone)
    }

    fn pending_copy(
        &self,
        request: &ImageRequest,
        name: String,
        refetch: bool,
    ) -> Shared<PendingCopy> {
        let mut running = self
            .inner
            .pending_images
            .running
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        running.retain(|_, pending| pending.upgrade().is_some());
        let key = (name.clone(), request.kind, refetch);
        if let Some(pending) = running.get(&key).and_then(WeakShared::upgrade) {
            return pending;
        }
        let (media, request) = (self.clone(), request.clone());
        let fetch = async move { media.fetch_copy(request, name, refetch).await.map(Arc::new) };
        let pending = fetch.boxed().shared();
        if let Some(weak) = pending.downgrade() {
            running.insert(key, weak);
        }
        pending
    }

    async fn fetch_copy(
        &self,
        request: ImageRequest,
        name: String,
        refetch: bool,
    ) -> Result<Vec<u8>, TransferError> {
        let cache = self.inner.images.clone();
        let stored = {
            let name = name.clone();
            self.inner
                .tasks
                .run_blocking(move || {
                    if refetch {
                        cache.remove(&name);
                        return None;
                    }
                    cache.read(&name)
                })
                .await
                .flatten()
        };
        let limits = &self.inner.image_limits;
        let limit = limits.of(request.kind);
        if let Some(bytes) = stored {
            // Another kind of request, or a build without these limits, may
            // have stored more than this one takes.
            return if limit.admits(&bytes) {
                Ok(bytes)
            } else {
                Err(too_large_for_its_kind())
            };
        }
        if let Some(local) = self.inner.outbox.local_file(uri_of(&request.source)) {
            let path = local?;
            return tokio::fs::read(path)
                .await
                .map_err(|error| TransferError::new(TransferFailure::NotFound, error.to_string()));
        }
        // Decrypting makes a plaintext as long as the ciphertext beside it.
        let held_per_byte = match (&request.source, request.shrink) {
            (MediaSource::Plain(_), None) => 1,
            (MediaSource::Plain(_), Some(_)) => HELD_PER_BYTE,
            (MediaSource::Encrypted(_), _) => 2,
        };
        let uri = uri_of(&request.source);
        let (fetched, reservation) = fetch_bytes_reserving(
            &self.inner.net,
            uri,
            request.copy,
            limit.bytes,
            limits.memory,
            held_per_byte,
            Attempts::WaitingOutRateLimits,
        )
        .await?;
        crate::crypto::pause::at(HOLDING_A_FETCHED_IMAGE).await;
        let source = request.source.clone();
        let tasks = &self.inner.tasks;
        let shrink = request.shrink;
        let (plain, smaller) = tasks
            .run_blocking(move || {
                let plain = match source {
                    MediaSource::Plain(_) => fetched,
                    MediaSource::Encrypted(file) => {
                        let plain = decrypt_bytes(&fetched, (*file).into())?;
                        drop(fetched);
                        plain
                    }
                };
                if !declares_at_most(&plain, limit.pixels) {
                    return Err(too_large_for_its_kind());
                }
                let smaller = shrink.and_then(|side| Smaller::of(&plain, side));
                Ok((plain, smaller))
            })
            .await
            .unwrap_or_else(|| Err(account_ended()))?;
        // Waited for with the bytes still counted: nothing that holds a
        // share of this budget waits for one of the other.
        let pixels = match &smaller {
            Some(smaller) => {
                let fitting = limits.shrinking.reserve_whole(smaller.takes()).await;
                Some(fitting.ok_or_else(too_large_for_its_kind)?)
            }
            None => None,
        };
        let cache = self.inner.images.clone();
        tasks
            .run_blocking(move || {
                let _held = (reservation, pixels);
                let kept = match smaller {
                    Some(smaller) => smaller.drawn(plain, Encoding::Smallest),
                    None => plain,
                };
                if kept.len() <= MAX_CACHED_IMAGE_BYTES
                    && let Err(error) = cache.store(&name, &kept)
                {
                    eprintln!("meteor: storing an image failed: {error}");
                }
                kept
            })
            .await
            .ok_or_else(account_ended)
    }
}

fn account_ended() -> TransferError {
    TransferError::from(OpError::new(
        ErrorCode::SessionEnded,
        "The account has ended",
    ))
}

/// Stores the image at `path` as what `request` would have fetched.
pub(super) fn keep_image(cache: &DiskCache, path: &Path, request: &ImageRequest) {
    let fits = std::fs::metadata(path)
        .is_ok_and(|metadata| metadata.len() <= MAX_CACHED_IMAGE_BYTES as u64);
    if !fits {
        return;
    }
    if let (Some(name), Ok(bytes)) = (request.cache_name(), std::fs::read(path))
        && let Err(error) = cache.store(&name, &bytes)
    {
        eprintln!("meteor: keeping a sent image failed: {error}");
    }
}

/// What kind of image the cache holds of `url`, if it has it.
pub(super) fn cached_mime_type(cache: &DiskCache, url: &OwnedMxcUri) -> Option<String> {
    let request = ImageRequest::file(MediaSource::Plain(url.clone()));
    let bytes = cache.read(&request.cache_name()?)?;
    let format = image::guess_format(&bytes).ok()?;
    Some(format.to_mime_type().to_owned())
}

fn failed_image(failure: TransferFailure, message: String) -> OpError {
    OpError::new(failure.into(), format!("Failed to load image: {message}"))
}

#[cfg(test)]
#[path = "images_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "image_limits_tests.rs"]
mod limit_tests;
