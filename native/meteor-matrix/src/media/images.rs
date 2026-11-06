//! Images for the widgets that show them: thumbnails, avatars and originals,
//! fetched once and then read from a cache of their own, which is not leased
//! out but handed over as bytes.

use super::{
    Media,
    disk_cache::{DiskCache, digest_name},
    fetch::{Copy, decrypt_bytes, fetch_bytes, uri_of},
    outgoing_image::decodes,
    transfers::TransferError,
};
use futures_util::future::{BoxFuture, FutureExt, Shared, WeakShared};
use meteor_dto::{ErrorCode, HubError, TransferFailure};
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

const MESSAGE_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(20);
/// The gallery asks for originals directly, which can be many megabytes; they
/// get the same budget as audio rather than the per-step thumbnail one.
const MESSAGE_ORIGINAL_IMAGE_DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(60);

type PendingCopy = BoxFuture<'static, Result<Arc<Vec<u8>>, TransferError>>;

/// Copies on their way, by name and whether the stored one was ruled out: a
/// timeline that asks for an image twice fetches it once, while nothing older
/// than a refetch stands in for it. Only those waiting keep a fetch going, so
/// that a time limit ends one wait and not the others, and the last to leave
/// ends the fetch.
#[derive(Default)]
pub(super) struct PendingImages {
    running: Mutex<HashMap<(String, bool), WeakShared<PendingCopy>>>,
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
}

impl ImageRequest {
    pub(super) fn file(source: MediaSource) -> Self {
        Self {
            source,
            copy: Copy::File,
        }
    }

    /// The source and format of the copy, in whatever order: there is one
    /// file per pair, and the name is all that links them.
    fn cache_name(&self) -> Option<String> {
        let mut canonical = serde_json::to_vec(&self.source).ok()?;
        canonical.extend_from_slice(format!("{:?}", self.copy).as_bytes());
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
        (
            Label::Generated,
            ImageRequest {
                source: source.clone(),
                copy: Copy::Thumbnail {
                    width: width.max(1),
                    height: height.max(1),
                    animated,
                },
            },
        )
    });
    let attached = thumbnail_source.map(|source| (Label::Attached, ImageRequest::file(source)));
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
    ) -> Result<Option<Vec<u8>>, HubError> {
        let original = format.original;
        let requests = message_image_requests(source, thumbnail_source, format);
        if requests.is_empty() {
            return Ok(None);
        }
        self.first_usable_copy(requests, original, refetch)
            .await
            .map(Some)
    }

    /// An avatar, or anything else that is addressed only by its mxc URI:
    /// the thumbnail, or else the file for servers that can't make one.
    /// `original` skips the thumbnail so animated images keep their frames.
    pub async fn mxc_image(
        &self,
        url: &str,
        width: u32,
        height: u32,
        original: bool,
        refetch: bool,
    ) -> Result<Option<Vec<u8>>, HubError> {
        if url.is_empty() {
            return Ok(None);
        }
        let source = MediaSource::Plain(OwnedMxcUri::from(url.to_owned()));
        let file = ImageRequest::file(source.clone());
        if original {
            return self
                .timed_copy(&file, refetch, MESSAGE_IMAGE_DOWNLOAD_TIMEOUT)
                .await
                .map(Some)
                .map_err(|error| failed_image(error.failure, error.message));
        }
        let thumbnail = ImageRequest {
            source,
            copy: Copy::Thumbnail {
                width: width.max(1),
                height: height.max(1),
                animated: false,
            },
        };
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
    ) -> Result<Vec<u8>, HubError> {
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
    /// before it stands in for what comes after it.
    async fn is_usable(&self, label: Label, is_last: bool, bytes: &Arc<Vec<u8>>) -> bool {
        if label != Label::Attached || is_last {
            return true;
        }
        let bytes = Arc::clone(bytes);
        self.inner
            .tasks
            .run_blocking(move || decodes(&bytes))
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
        let key = (name.clone(), refetch);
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
        if let Some(bytes) = stored {
            return Ok(bytes);
        }
        if let Some(local) = self.inner.outbox.local_file(uri_of(&request.source)) {
            let path = local?;
            return tokio::fs::read(path)
                .await
                .map_err(|error| TransferError::new(TransferFailure::NotFound, error.to_string()));
        }
        let fetched = fetch_bytes(&self.inner.net, uri_of(&request.source), request.copy).await?;
        let source = request.source.clone();
        let cache = self.inner.images.clone();
        let plain = self
            .inner
            .tasks
            .run_blocking(move || {
                let plain = match source {
                    MediaSource::Plain(_) => fetched,
                    MediaSource::Encrypted(file) => decrypt_bytes(&fetched, (*file).into())?,
                };
                if plain.len() <= MAX_CACHED_IMAGE_BYTES
                    && let Err(error) = cache.store(&name, &plain)
                {
                    eprintln!("meteor: storing an image failed: {error}");
                }
                Ok(plain)
            })
            .await;
        plain.unwrap_or_else(|| {
            Err(TransferError::from(HubError::new(
                ErrorCode::SessionEnded,
                "The account has ended",
            )))
        })
    }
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

fn failed_image(failure: TransferFailure, message: String) -> HubError {
    HubError::new(failure.into(), format!("Failed to load image: {message}"))
}

#[cfg(test)]
#[path = "images_tests.rs"]
mod tests;
