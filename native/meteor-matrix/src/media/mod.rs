//! Media of messages and rooms: downloads and uploads, encrypted attachments,
//! images and thumbnails, the caches behind them and the transfers that
//! report on them.
//!
//! Bodies go to and from files a chunk at a time, encrypted or not, so what a
//! file weighs does not show in memory. What the image widgets ask for is
//! small enough to go through memory, as it ends up there anyway.

mod blurhash;
mod disk_cache;
mod downloads;
mod fetch;
pub(crate) use fetch::{IDLE_TIMEOUT, NO_TIMEOUT};
mod files;
#[cfg(test)]
pub(crate) mod heap_peak;
mod image_metadata;
mod images;
mod memory_budget;
mod outbox;
mod outgoing;

mod outgoing_image;
mod pack_copy;
mod replace;
mod room_history;
mod small_avatar;
pub(crate) use small_avatar::{AvatarReach, small_avatar, small_avatar_once};
#[cfg(test)]
pub(crate) mod test_server;
mod transfers;
mod upload;
mod video_metadata;

pub use downloads::SaveRequest;
pub use files::FileRequest;
pub use images::MessageImageFormat;
pub use outbox::Recipe;
pub use outgoing::{
    AttachmentBytes, Destination, FileAttachment, ImageAttachment, KeepMetadata, PictureAttachment,
    VideoAttachment, VideoThumbnailFile, VoiceAttachment,
};
pub use pack_copy::PackCopy;

use crate::accounts::{Account, AccountEvent, AccountTasks, events::MediaFileProgress};
use crate::error::OpError;
use disk_cache::DiskCache;
use files::PendingFiles;
use futures_util::future::AbortHandle;
use images::PendingImages;
use meteor_dto::{ErrorCode, TransferData, TransferPhase};
use meteor_net::Net;
use meteor_store::Store;
use outbox::Outbox;
use ruma::{OwnedMxcUri, events::room::MediaSource};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, Weak},
};
use tokio::sync::{OnceCell, Semaphore};
use transfers::{Direction, Transfers};

/// Reads a media source as Dart holds it, which `what` names in the error.
pub fn media_source(json: &str, what: &str) -> Result<MediaSource, OpError> {
    serde_json::from_str(json).map_err(|error| OpError::invalid(format!("Invalid {what}: {error}")))
}

/// Where the events of an account's media go.
#[derive(Clone)]
pub(crate) struct Emitter {
    event: Arc<dyn Fn(AccountEvent) + Send + Sync>,
    progress: Arc<dyn Fn(MediaFileProgress) + Send + Sync>,
}

impl Emitter {
    fn of_account(account: &Arc<Account>) -> Self {
        let (for_event, for_progress) = (Arc::downgrade(account), Arc::downgrade(account));
        Self {
            event: Arc::new(move |event| {
                if let Some(account) = Weak::upgrade(&for_event) {
                    account.emit(event);
                }
            }),
            progress: Arc::new(move |progress| {
                if let Some(account) = Weak::upgrade(&for_progress) {
                    account.emit_media_progress(progress);
                }
            }),
        }
    }

    pub(crate) fn new(
        event: impl Fn(AccountEvent) + Send + Sync + 'static,
        progress: impl Fn(MediaFileProgress) + Send + Sync + 'static,
    ) -> Self {
        Self {
            event: Arc::new(event),
            progress: Arc::new(progress),
        }
    }

    fn emit(&self, event: AccountEvent) {
        (self.event)(event);
    }

    fn emit_progress(&self, progress: MediaFileProgress) {
        (self.progress)(progress);
    }
}

/// The media of one account. Cheap to clone.
#[derive(Clone)]
pub struct Media {
    inner: Arc<Inner>,
}

struct Inner {
    net: Net,
    store: Arc<Store>,
    tasks: AccountTasks,
    emitter: Emitter,
    /// Files for the players.
    files: Arc<DiskCache>,
    /// What the image widgets asked for.
    images: Arc<DiskCache>,
    pending_files: PendingFiles,
    pending_images: PendingImages,
    image_limits: images::ImageLimits,
    /// Holds what running downloads got so far.
    temporary: PathBuf,
    /// Names the files that saves write next to their destinations.
    saving_journal: PathBuf,
    transfers: Transfers,
    /// What goes out until the server has it.
    outbox: Outbox,
    /// The attempts under way, by transfer.
    running_uploads: Mutex<HashMap<String, AbortHandle>>,
    large_upload_slots: Semaphore,
    max_upload_size: OnceCell<u64>,
}

impl Media {
    /// `root` holds everything of this account's media.
    pub(crate) fn open(account: &Arc<Account>, net: Net, store: Arc<Store>, root: &Path) -> Self {
        let emitter = Emitter::of_account(account);
        Self::with_emitter(net, store, root, account.tasks().clone(), emitter)
    }

    pub(crate) fn with_emitter(
        net: Net,
        store: Arc<Store>,
        root: &Path,
        tasks: AccountTasks,
        emitter: Emitter,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                net,
                store,
                files: Arc::new(DiskCache::new(root.join("files"), files::MAX_CACHE_BYTES)),
                images: Arc::new(DiskCache::new(root.join("images"), images::MAX_CACHE_BYTES)),
                pending_files: PendingFiles::default(),
                pending_images: PendingImages::default(),
                image_limits: images::ImageLimits::default(),
                temporary: root.join("transfers"),
                saving_journal: root.join("saving"),
                transfers: Transfers::new(emitter.clone(), tasks.clone(), root.join("outbox")),
                outbox: Outbox::new(root.join("outbox")),
                running_uploads: Mutex::default(),
                large_upload_slots: Semaphore::new(upload::MAX_CONCURRENT_LARGE_UPLOADS),
                max_upload_size: OnceCell::new(),
                tasks,
                emitter,
            }),
        }
    }

    /// Clears what was running when the app last quit, and brings back the
    /// transfers of the attachments the queue still holds. Needs nothing of
    /// the network, and nothing of what it removes is running yet.
    /// Holds images to `limits`, for tests that would rather not fetch
    /// hundreds of megabytes to reach the real ones.
    #[cfg(test)]
    fn with_image_limits(mut self, limits: images::ImageLimits) -> Self {
        match Arc::get_mut(&mut self.inner) {
            Some(inner) => inner.image_limits = limits,
            None => panic!("the media was shared before its limits were set"),
        }
        self
    }

    pub(crate) async fn recover_from_last_run(&self) {
        let rows = self.inner.store.read(|tx| tx.all_sends()).await.ok();
        let media = self.clone();
        let _ = self
            .inner
            .tasks
            .run_blocking(move || {
                media.inner.files.remove_partial_files();
                media.inner.images.remove_partial_files();
                let _ = std::fs::remove_dir_all(&media.inner.temporary);
                replace::remove_staged_leftovers(&media.inner.saving_journal);
                if let Some(rows) = rows {
                    media
                        .inner
                        .outbox
                        .keep_only(&outbox::folders_of_rows(&rows));
                    media.restore_uploads(&rows);
                }
            })
            .await;
    }

    /// Brings the media at `source` to where `places` says, as
    /// [`fetch::fetch`] does. What is yet to reach the server comes from the
    /// outbox, which asks `room` for all of it at once.
    async fn fetch_file(
        &self,
        source: &MediaSource,
        declared_size: Option<u64>,
        places: &fetch::FetchPlaces<'_>,
        report: impl FnMut(transfers::Step) -> Result<(), fetch::DownloadError>,
        room: &mut impl fetch::Room,
    ) -> Result<(), fetch::DownloadError> {
        let Some(local) = self.inner.outbox.local_file(fetch::uri_of(source)) else {
            let (net, tasks) = (&self.inner.net, &self.inner.tasks);
            return fetch::fetch(net, tasks, source, declared_size, places, report, room).await;
        };
        let local = local.map_err(transfers::TransferError::from)?;
        let unreadable = |error: std::io::Error| {
            let message = format!("Could not read the attachment: {error}");
            transfers::TransferError::new(fetch::local_failure(&error), message)
        };
        let size = tokio::fs::metadata(&local).await.map_err(unreadable)?.len();
        room.before_writing(size, Some(size)).await?;
        let finished = places.finished.to_owned();
        let copied = self
            .inner
            .tasks
            .run_blocking(move || fetch::copy_whole(&local, &finished))
            .await
            .ok_or(fetch::DownloadError::Stopped)?;
        copied.map_err(unreadable)?;
        Ok(())
    }

    /// What kind of image the cache holds of `url`, for a pack that doesn't
    /// say. `None` if it doesn't hold it.
    pub(crate) async fn cached_image_mime_type(&self, url: OwnedMxcUri) -> Option<String> {
        let cache = self.inner.images.clone();
        self.inner
            .tasks
            .run_blocking(move || images::cached_mime_type(&cache, &url))
            .await
            .flatten()
    }

    async fn blocking<T: Send + 'static>(
        &self,
        work: impl FnOnce() -> T + Send + 'static,
    ) -> Result<T, OpError> {
        self.inner
            .tasks
            .run_blocking(work)
            .await
            .ok_or_else(|| OpError::new(ErrorCode::SessionEnded, "The account has ended"))
    }

    /// The transfers of this account, for a Dart isolate that starts over
    /// after a hot restart.
    pub fn transfers(&self) -> Vec<TransferData> {
        self.inner.transfers.list()
    }

    /// Forgets a transfer that is no longer running.
    pub fn dismiss_transfer(&self, id: &str) -> Result<(), OpError> {
        self.inner.transfers.dismiss(id)?;
        self.forget_download(id);
        Ok(())
    }

    /// Stops a download. Returns `false` when it finished first. What it got
    /// goes with it, as starting over is what a cancel asks for.
    pub fn cancel_download(&self, id: &str) -> bool {
        let cancelled = self.inner.transfers.cancel_download(id);
        if cancelled {
            self.forget_download(id);
        }
        cancelled
    }

    /// Starts over a failed or cancelled download, from what a failed one got.
    pub fn retry_download(&self, id: &str) -> Result<(), OpError> {
        let request = self
            .inner
            .transfers
            .download_request(id)
            .ok_or_else(|| OpError::not_found("The transfer is gone"))?;
        if let Some(attempt) = self.inner.transfers.restart(id, TransferPhase::Preparing) {
            self.start_download_attempt(id, request, attempt);
        }
        Ok(())
    }

    /// `Some` with the send queue's transaction when the transfer is an
    /// upload, which the queue owns.
    pub fn upload_of_transfer(&self, id: &str) -> Option<ruma::OwnedTransactionId> {
        match self.inner.transfers.direction(id)? {
            Direction::Upload(transaction_id) => Some(transaction_id),
            Direction::Download => None,
        }
    }
}
