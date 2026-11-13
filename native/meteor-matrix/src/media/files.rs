//! Plain copies of message videos and audio for the platform players, which
//! play files: downloaded, and decrypted if the room is encrypted, once per
//! file, then read from disk. A download that failed carries on where it
//! stopped the next time the file is asked for.

use super::{
    Media,
    disk_cache::{Cover, DiskCache, Reserved, Wanted, digest_name, touch},
    fetch::{self, DownloadError, FetchPlaces, uri_of},
    transfers::Step,
};
use crate::accounts::events::MediaFileProgress;
use futures_util::future::{BoxFuture, FutureExt, Shared};
use meteor_dto::{ErrorCode, HubError, MediaFileLease};
use ruma::events::room::MediaSource;
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex, PoisonError},
    time::{Duration, Instant},
};

pub(super) const MAX_CACHE_BYTES: u64 = 1024 * 1024 * 1024;
/// Progress reaches Dart this often at most, which is plenty for a ring.
const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);

/// Downloads nobody asked for share their line with what the user is
/// waiting for, so only this many run at once.
const MAX_UNASKED_DOWNLOADS: usize = 2;
/// A body that does not say its length reserves this much more whenever it
/// outgrows what it has, and not for every chunk of it.
const UNSIZED_STEP: u64 = 1024 * 1024;

type Pending = Shared<BoxFuture<'static, Result<PathBuf, HubError>>>;

/// Downloads in flight, by file and size limit: a file asked for twice is
/// fetched once, and never cut short for a request without a limit by one
/// with it. Requests with different limits take turns, as they share the
/// partial file.
pub(super) struct PendingFiles {
    running: Mutex<std::collections::HashMap<(PathBuf, Option<u64>), Pending>>,
    turns: Mutex<std::collections::HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>,
    /// Taken by the requests with a size limit, which are the ones that
    /// download without being asked to.
    unasked: tokio::sync::Semaphore,
}

impl Default for PendingFiles {
    fn default() -> Self {
        Self {
            running: Mutex::default(),
            turns: Mutex::default(),
            unasked: tokio::sync::Semaphore::new(MAX_UNASKED_DOWNLOADS),
        }
    }
}

impl PendingFiles {
    fn turn(&self, path: &Path) -> Arc<tokio::sync::Mutex<()>> {
        let mut turns = self.turns.lock().unwrap_or_else(PoisonError::into_inner);
        turns.retain(|_, turn| Arc::strong_count(turn) > 1);
        turns.entry(path.to_owned()).or_default().clone()
    }
}

/// What [`Media::media_file`] is asked for.
pub struct FileRequest {
    /// As Dart sent it, which progress is reported under.
    pub source_json: String,
    pub source: MediaSource,
    /// `file_name` and `mime_type` give the copy its extension, which some
    /// players go by.
    pub file_name: Option<String>,
    pub mime_type: Option<String>,
    pub declared_size: Option<u64>,
    /// Larger files are not fetched for this request, such as media that
    /// would download only because it scrolled into view.
    pub size_limit: Option<u64>,
    /// The port generation of the isolate asking, which the lease ends with.
    pub port: Option<u32>,
}

fn too_large() -> HubError {
    HubError::new(
        ErrorCode::TooLarge,
        "The file is larger than the media cache",
    )
}

fn no_room() -> HubError {
    HubError::new(
        ErrorCode::TooLarge,
        "The media cache has no room for the file",
    )
}

/// What a download of `size` bytes holds on disk at most before it lands: an
/// encrypted one what it fetched and the decrypted copy of that.
fn peak_of(source: &MediaSource, size: u64) -> u64 {
    match source {
        MediaSource::Plain(_) => size,
        MediaSource::Encrypted(_) => size.saturating_mul(2),
    }
}

/// A full disk is told apart from the rest by the kind of the error.
fn local_error(context: &str, error: &std::io::Error) -> HubError {
    HubError::new(
        fetch::local_failure(error).into(),
        format!("{context}: {error}"),
    )
}

fn session_ended() -> HubError {
    HubError::new(ErrorCode::SessionEnded, "The account has ended")
}

impl Media {
    /// Returns a playable copy of the message's media, fetching it first
    /// unless it is cached, leased until [`Self::release_media_file`]. A
    /// download that turns out larger than the limit, whatever the sender
    /// declared, stops with [`ErrorCode::TooLarge`], and so does one with a
    /// limit that the downloads under way leave no room for in the cache.
    /// Without a limit it is what the user waits for, which copies go for
    /// and which only a full disk stops.
    pub async fn media_file(&self, request: FileRequest) -> Result<MediaFileLease, HubError> {
        let cache = &self.inner.files;
        let name = cache_name(
            &request.source,
            request.file_name.as_deref(),
            request.mime_type.as_deref(),
        )
        .ok_or_else(|| HubError::invalid("Invalid media address"))?;
        let max_bytes = request
            .size_limit
            .map_or(cache.budget(), |limit| limit.min(cache.budget()));
        if request.declared_size.is_some_and(|size| size > max_bytes) {
            return Err(too_large());
        }
        let path = cache.path_of(&name);
        // Taken before looking, so eviction either removed the copy already
        // or leaves it alone from now on.
        let lease = cache.lease(&path, request.port)?;
        let fetched = self.fetch_unless_cached(request, name, max_bytes).await;
        match fetched {
            Ok(path) => Ok(MediaFileLease {
                path: path.to_string_lossy().into_owned(),
                lease,
            }),
            Err(error) => {
                cache.release(lease);
                Err(error)
            }
        }
    }

    /// Releasing twice is harmless.
    pub fn release_media_file(&self, lease: u64) {
        self.inner.files.release(lease);
    }

    async fn fetch_unless_cached(
        &self,
        request: FileRequest,
        name: String,
        max_bytes: u64,
    ) -> Result<PathBuf, HubError> {
        let path = self.inner.files.path_of(&name);
        if path.is_file() {
            touch(&path);
            return Ok(path);
        }
        let key = (path, request.size_limit);
        let pending = {
            let mut running = self
                .inner
                .pending_files
                .running
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            running
                .entry(key.clone())
                .or_insert_with(|| {
                    let media = self.clone();
                    async move { media.download_to_cache(request, name, max_bytes).await }
                        .boxed()
                        .shared()
                })
                .clone()
        };
        let result = pending.clone().await;
        let mut running = self
            .inner
            .pending_files
            .running
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        // A later request for the same file may already have started its own.
        if running
            .get(&key)
            .is_some_and(|current| current.ptr_eq(&pending))
        {
            running.remove(&key);
        }
        result
    }

    /// Ends with the account: what it got stays for nobody, so the partial
    /// files go on the next start.
    async fn download_to_cache(
        self,
        request: FileRequest,
        name: String,
        max_bytes: u64,
    ) -> Result<PathBuf, HubError> {
        let cancelled = self.inner.tasks.token().clone();
        let download = self.download_in_turn(request, name, max_bytes);
        cancelled
            .run_until_cancelled(download)
            .await
            .ok_or_else(session_ended)?
    }

    async fn download_in_turn(
        &self,
        request: FileRequest,
        name: String,
        max_bytes: u64,
    ) -> Result<PathBuf, HubError> {
        let cache = self.inner.files.clone();
        let path = cache.path_of(&name);
        // Before the turn: a request for the same file that the user waits
        // for must not stand behind this one in the line.
        let _slot = match request.size_limit {
            Some(_) => self.inner.pending_files.unasked.acquire().await.ok(),
            None => None,
        };
        let turn = self.inner.pending_files.turn(&path);
        let _turn = turn.lock().await;
        if path.is_file() {
            return Ok(path);
        }
        let declared_peak = peak_of(&request.source, request.declared_size.unwrap_or(0));
        let wanted = match request.size_limit {
            Some(_) => Wanted::ByNobody,
            None => Wanted::ByTheUser,
        };
        let reserved = cache
            .reserve(&name, declared_peak, wanted)
            .ok_or_else(no_room)?;
        let prepared = cache.clone();
        self.blocking(move || {
            prepared.prepare()?;
            prepared.make_room();
            Ok::<_, std::io::Error>(())
        })
        .await?
        .map_err(|error| local_error("Could not prepare the media cache", &error))?;
        let partial = cache.partial_path_of(&name);
        let fetched = cache.fetched_path_of(&name);
        let places = FetchPlaces {
            partial: &partial,
            finished: &fetched,
        };
        let mut too_much = false;
        let mut last_report = None::<Instant>;
        let emitter = self.inner.emitter.clone();
        let source_json = request.source_json;
        let report = |step| {
            let Step::Progress {
                transferred, total, ..
            } = step
            else {
                return Ok(());
            };
            if transferred > max_bytes || total.is_some_and(|total| total > max_bytes) {
                too_much = true;
                return Err(DownloadError::Stopped);
            }
            if last_report.is_none_or(|at: Instant| at.elapsed() >= PROGRESS_INTERVAL) {
                last_report = Some(Instant::now());
                emitter.emit_progress(MediaFileProgress {
                    source: source_json.clone(),
                    transferred,
                    total,
                });
            }
            Ok(())
        };
        let mut room = CacheRoom {
            media: self,
            reserved,
            source: &request.source,
            max_bytes,
            stopped: None,
        };
        let fetched = self
            .fetch_file(
                &request.source,
                request.declared_size,
                &places,
                report,
                &mut room,
            )
            .await;
        if too_much {
            return Err(too_large());
        }
        let CacheRoom {
            reserved, stopped, ..
        } = room;
        if let Some(stopped) = stopped {
            return Err(stopped);
        }
        fetched.map_err(hub_error)?;
        let finished = path.clone();
        let source = request.source;
        let landed = self
            .blocking(move || land(&cache, &name, &source, &finished, reserved))
            .await?;
        landed?;
        Ok(path)
    }
}

/// What a download into the cache holds of the budget, which it raises
/// before every write: copies go before the write that needs their room, and
/// one nobody asked for stops before it writes what does not fit.
struct CacheRoom<'a> {
    media: &'a Media,
    reserved: Reserved,
    source: &'a MediaSource,
    max_bytes: u64,
    stopped: Option<HubError>,
}

impl CacheRoom<'_> {
    fn stop(&mut self, why: HubError) -> Result<(), DownloadError> {
        self.stopped = Some(why);
        Err(DownloadError::Stopped)
    }
}

impl fetch::Room for CacheRoom<'_> {
    async fn before_writing(
        &mut self,
        length: u64,
        total: Option<u64>,
    ) -> Result<(), DownloadError> {
        if length > self.max_bytes {
            return self.stop(too_large());
        }
        let size = match total {
            Some(total) => total.max(length),
            None => length.next_multiple_of(UNSIZED_STEP).min(self.max_bytes),
        };
        match self.reserved.cover(peak_of(self.source, size)) {
            Cover::Held => Ok(()),
            Cover::Raised => {
                let cache = self.media.inner.files.clone();
                self.media
                    .blocking(move || cache.make_room())
                    .await
                    .map_err(|_| DownloadError::Stopped)
            }
            Cover::Refused => self.stop(no_room()),
        }
    }
}

/// Puts the fetched file under its final name, decrypted if it has to be,
/// which is when it stops being what the download `reserved`.
fn land(
    cache: &Arc<DiskCache>,
    name: &str,
    source: &MediaSource,
    path: &Path,
    reserved: Reserved,
) -> Result<(), HubError> {
    let fetched = cache.fetched_path_of(name);
    let plain = match source {
        MediaSource::Plain(_) => fetched.clone(),
        MediaSource::Encrypted(file) => {
            let decrypted = cache.decrypted_path_of(name);
            let info = file.as_ref().clone().into();
            let result = fetch::decrypt(&fetched, &decrypted, info, |_| Ok(()));
            if let Err(error) = result {
                let _ = std::fs::remove_file(&decrypted);
                let _ = std::fs::remove_file(&fetched);
                return Err(hub_error(error));
            }
            decrypted
        }
    };
    let size = std::fs::metadata(&plain).map_or(0, |metadata| metadata.len());
    std::fs::rename(&plain, path)
        .map_err(|error| local_error("Could not store the media", &error))?;
    let _ = std::fs::remove_file(&fetched);
    drop(reserved);
    cache.grew_by(size);
    Ok(())
}

fn hub_error(error: DownloadError) -> HubError {
    match error {
        // A file too large is told apart before this, which leaves the end of
        // the account.
        DownloadError::Stopped => session_ended(),
        DownloadError::Failed(error) => error.into(),
    }
}

/// Named after a digest of the whole source, which never changes for its
/// content: the address alone would give an encrypted file and a plain one,
/// or two encryptions of it, the same copy. The extension is the one of the
/// file it was sent as.
fn cache_name(
    source: &MediaSource,
    file_name: Option<&str>,
    mime_type: Option<&str>,
) -> Option<String> {
    uri_of(source).parts().ok()?;
    let canonical = serde_json::to_vec(source).ok()?;
    let mut name = digest_name(&canonical);
    if let Some(extension) = file_name
        .and_then(|name| Path::new(name).extension())
        .and_then(|extension| extension.to_str())
        .filter(|extension| {
            extension.len() <= 8 && extension.chars().all(|c| c.is_ascii_alphanumeric())
        })
        .map(str::to_ascii_lowercase)
        .or_else(|| mime_type.and_then(extension_for_mime).map(str::to_owned))
    {
        name.push('.');
        name.push_str(&extension);
    }
    Some(name)
}

fn extension_for_mime(mime_type: &str) -> Option<&'static str> {
    let essence = mime_type.split(';').next()?.trim().to_ascii_lowercase();
    Some(match essence.as_str() {
        "video/mp4" => "mp4",
        "video/webm" | "audio/webm" => "webm",
        "video/quicktime" => "mov",
        "video/x-matroska" => "mkv",
        "video/ogg" => "ogv",
        "audio/ogg" => "ogg",
        "audio/opus" => "opus",
        "audio/mpeg" => "mp3",
        "audio/mp4" | "audio/x-m4a" => "m4a",
        "audio/aac" => "aac",
        "audio/wav" | "audio/x-wav" => "wav",
        "audio/flac" => "flac",
        _ => return None,
    })
}

#[cfg(test)]
#[path = "files_tests.rs"]
mod tests;
