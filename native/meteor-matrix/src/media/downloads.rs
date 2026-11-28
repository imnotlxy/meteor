//! Saves a message's file to where the user chose, in steps that report
//! their progress: download into a private temporary folder, decrypt there
//! if the file is encrypted, then write it to the destination. What a failed
//! attempt downloaded stays, so that retrying carries on from there.
//!
//! The destination is replaced only by a complete file, see [`super::replace`].

use super::{
    Media,
    disk_cache::create_private_folder,
    fetch::{self, DownloadError, FetchPlaces, local_failure},
    replace::{ReplaceError, ReplacePlaces, followed_link, replace_file},
    transfers::{Control, DownloadControl, Outcome, Step, TransferError, TransferMachine},
};
use meteor_dto::{ErrorCode, HubError, TransferFailure, TransferPhase};
use ruma::{OwnedRoomId, events::room::MediaSource};
use std::{
    collections::HashMap,
    fs::File,
    io::{self, ErrorKind},
    path::{Path, PathBuf},
    sync::{
        Arc, LazyLock, Mutex, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::sync::OwnedMutexGuard;

pub(super) struct DownloadRequest {
    /// As Dart sent it, so Dart can find the download of a message again.
    pub media_source: String,
    pub source: MediaSource,
    pub destination: PathBuf,
    /// The size the message declares, the total to show when the server
    /// sends no length, as chunked responses do.
    pub declared_size: Option<u64>,
}

/// One saved file, as the command names it.
pub struct SaveRequest {
    pub room_id: OwnedRoomId,
    pub media_source: String,
    pub source: MediaSource,
    pub destination: PathBuf,
    pub file_name: String,
    pub declared_size: Option<u64>,
}

fn next_download_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    format!("download:{}", NEXT.fetch_add(1, Ordering::Relaxed))
}

/// What the attempts of a download hold on to.
struct DownloadPaths {
    /// What the server sent so far, which outlives a failed attempt.
    partial: PathBuf,
    /// Of this attempt alone, as an aborted one may still be winding down.
    attempt: PathBuf,
}

fn file_name_of(id: &str) -> String {
    id.chars()
        .map(|character| {
            if character.is_ascii_alphanumeric() {
                character
            } else {
                '-'
            }
        })
        .collect()
}

impl Media {
    /// Starts saving a message's file and returns the id of the transfer that
    /// reports on it.
    pub fn start_file_download(&self, request: SaveRequest) -> String {
        let id = next_download_id();
        let SaveRequest {
            room_id,
            media_source,
            source,
            destination,
            file_name,
            declared_size,
        } = request;
        let request = Arc::new(DownloadRequest {
            media_source,
            source,
            destination,
            declared_size,
        });
        self.inner.transfers.insert(
            id.clone(),
            room_id,
            file_name,
            TransferMachine::new(TransferPhase::Preparing, request.declared_size),
            Control::Download(DownloadControl {
                request: request.clone(),
                task: None,
            }),
        );
        self.start_download_attempt(&id, request, 0);
        id
    }

    pub(super) fn start_download_attempt(
        &self,
        id: &str,
        request: Arc<DownloadRequest>,
        attempt: u32,
    ) {
        let media = self.clone();
        let task_id = id.to_owned();
        let mut task =
            tokio::spawn(async move { media.run_download(task_id, attempt, request).await });
        let abort = task.abort_handle();
        self.inner.transfers.set_task(id, attempt, abort.clone());
        // The account ending stops it like a cancel would, and waits for it.
        let token = self.inner.tasks.token().clone();
        self.inner.tasks.spawn_winding_down(async move {
            tokio::select! {
                () = token.cancelled() => {
                    abort.abort();
                    let _ = task.await;
                }
                _ = &mut task => {}
            }
        });
    }

    fn download_paths(&self, id: &str, attempt: u32) -> DownloadPaths {
        let name = file_name_of(id);
        DownloadPaths {
            partial: self.inner.temporary.join(format!("{name}.partial")),
            attempt: self.inner.temporary.join(format!("{name}-{attempt}")),
        }
    }

    /// What a cancelled or dismissed download got is of no more use.
    pub(super) fn forget_download(&self, id: &str) {
        let _ = std::fs::remove_file(self.download_paths(id, 0).partial);
    }

    /// Runs one attempt of a download until it completes, fails or is
    /// stopped. Dropping it midway, as aborting the task does, removes the
    /// attempt's files.
    async fn run_download(self, id: String, attempt: u32, request: Arc<DownloadRequest>) {
        let saved = self.download(&id, attempt, &request).await;
        let transfers = &self.inner.transfers;
        match saved {
            Ok(destination) => {
                if matches!(
                    transfers.update(&id, Some(attempt), Step::Complete),
                    Some((Outcome::Changed, TransferPhase::Completed))
                ) {
                    destination.keep();
                }
                self.forget_download(&id);
            }
            Err(DownloadError::Stopped) => {}
            Err(DownloadError::Failed(error)) => {
                transfers.update(
                    &id,
                    Some(attempt),
                    Step::Fail {
                        error,
                        retries_automatically: false,
                    },
                );
            }
        }
    }

    /// Reports progress, and tells the attempt to stop once it no longer
    /// counts.
    fn report(&self, id: &str, attempt: u32, step: Step) -> Result<(), DownloadError> {
        let transfers = &self.inner.transfers;
        match transfers.update(id, Some(attempt), step) {
            Some((_, phase)) if !phase.is_final() && transfers.is_current_attempt(id, attempt) => {
                Ok(())
            }
            _ => Err(DownloadError::Stopped),
        }
    }

    async fn download(
        &self,
        id: &str,
        attempt: u32,
        request: &DownloadRequest,
    ) -> Result<SavedFile, DownloadError> {
        let DownloadPaths {
            partial,
            attempt: folder,
        } = self.download_paths(id, attempt);
        let folder = self
            .run_blocking(move || {
                AttemptFolder::create(&folder).map_err(|error| {
                    TransferError::new(
                        local_failure(&error),
                        format!("Could not prepare the download: {error}"),
                    )
                    .into()
                })
            })
            .await?;
        let folder = Arc::new(folder);
        let fetched = folder.path.join("fetched");
        let places = FetchPlaces {
            partial: &partial,
            finished: &fetched,
        };
        // A save goes to where the user chose, not into the cache.
        self.fetch_file(
            &request.source,
            request.declared_size,
            &places,
            |step| self.report(id, attempt, step),
            &mut fetch::Unbounded,
        )
        .await?;

        let plain = match &request.source {
            MediaSource::Plain(_) => fetched,
            MediaSource::Encrypted(file) => {
                let decrypted = folder.path.join("decrypted");
                let info = file.as_ref().clone().into();
                let (media, id, output, folder) = (
                    self.clone(),
                    id.to_owned(),
                    decrypted.clone(),
                    folder.clone(),
                );
                let decrypted_file = self.run_blocking(move || {
                    let _folder = folder;
                    fetch::decrypt(&fetched, &output, info, |step| {
                        media.report(&id, attempt, step)
                    })
                });
                decrypted_file.await?;
                decrypted
            }
        };

        let destination = request.destination.clone();
        let target = self
            .run_blocking(move || Ok(followed_link(destination)))
            .await?;
        let turn = destination_lock(&target).lock_owned().await;
        let (media, id) = (self.clone(), id.to_owned());
        self.run_blocking(move || {
            let places = SavePlaces {
                input: &plain,
                attempt_folder: &folder.path,
                target,
            };
            media.save(&id, attempt, places, turn)
        })
        .await
    }

    /// An account that ends stops the attempt, which then has no one to
    /// report to.
    async fn run_blocking<T: Send + 'static>(
        &self,
        work: impl FnOnce() -> Result<T, DownloadError> + Send + 'static,
    ) -> Result<T, DownloadError> {
        self.inner
            .tasks
            .run_blocking(work)
            .await
            .unwrap_or(Err(DownloadError::Stopped))
    }

    fn save(
        &self,
        id: &str,
        attempt: u32,
        places: SavePlaces,
        turn: OwnedMutexGuard<()>,
    ) -> Result<SavedFile, DownloadError> {
        let SavePlaces {
            input,
            attempt_folder,
            target,
        } = places;
        let read_error = |error: std::io::Error| {
            TransferError::new(
                local_failure(&error),
                format!("Could not read the download: {error}"),
            )
        };
        let mut reader = File::open(input).map_err(read_error)?;
        let total = reader.metadata().map_err(read_error)?.len();
        let progress = |transferred| Step::Progress {
            phase: TransferPhase::Saving,
            transferred,
            total: Some(total),
        };
        self.report(id, attempt, progress(0))?;
        let places = ReplacePlaces {
            journal: &self.inner.saving_journal,
            private_folder: attempt_folder,
        };
        let replaced = replace_file(&target, &mut reader, &places, |transferred| {
            self.report(id, attempt, progress(transferred))
        });
        match replaced {
            Ok(replaced_a_file) => Ok(SavedFile::at(target, replaced_a_file, turn)),
            Err(ReplaceError::Stopped(stopped)) => Err(stopped),
            Err(ReplaceError::Input(error)) => Err(read_error(error).into()),
            Err(ReplaceError::Local(error)) => Err(TransferError::new(
                local_failure(&error),
                format!("Could not prepare saving the file: {error}"),
            )
            .into()),
            Err(ReplaceError::Destination(error)) => Err(TransferError::new(
                destination_failure(&error),
                format!("Could not save the file: {error}"),
            )
            .into()),
        }
    }
}

impl Media {
    /// Saves `bytes` the app made, such as an edited image, to where the user
    /// chose, which keeps what was there unless all of them are written.
    pub async fn save_file(&self, destination: PathBuf, bytes: Vec<u8>) -> Result<(), HubError> {
        let ended = || HubError::new(ErrorCode::SessionEnded, "Not logged in");
        let tasks = &self.inner.tasks;
        let target = tasks
            .run_blocking(move || followed_link(destination))
            .await
            .ok_or_else(ended)?;
        let turn = destination_lock(&target).lock_owned().await;
        let media = self.clone();
        tasks
            .run_blocking(move || {
                let _turn = turn;
                media.save_bytes(&target, &bytes)
            })
            .await
            .ok_or_else(ended)?
    }

    fn save_bytes(&self, target: &Path, bytes: &[u8]) -> Result<(), HubError> {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let folder = self.inner.temporary.join(format!(
            "file-save-{}",
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let failure = |code, error: io::Error| {
            HubError::new(code, format!("Could not save the file: {error}"))
        };
        let folder =
            AttemptFolder::create(&folder).map_err(|error| failure(local_code(&error), error))?;
        let places = ReplacePlaces {
            journal: &self.inner.saving_journal,
            private_folder: &folder.path,
        };
        let replaced = replace_file(target, &mut &bytes[..], &places, |_| {
            Ok::<(), std::convert::Infallible>(())
        });
        match replaced {
            Ok(_) => Ok(()),
            Err(ReplaceError::Destination(error)) => {
                let code = match destination_failure(&error) {
                    TransferFailure::StorageFull => ErrorCode::StorageFull,
                    TransferFailure::SaveDenied => ErrorCode::Forbidden,
                    _ => ErrorCode::Unknown,
                };
                Err(failure(code, error))
            }
            Err(ReplaceError::Input(error) | ReplaceError::Local(error)) => {
                Err(failure(local_code(&error), error))
            }
            Err(ReplaceError::Stopped(never)) => match never {},
        }
    }
}

fn local_code(error: &io::Error) -> ErrorCode {
    match local_failure(error) {
        TransferFailure::StorageFull => ErrorCode::StorageFull,
        _ => ErrorCode::Unknown,
    }
}

struct SavePlaces<'a> {
    /// The whole file, downloaded and decrypted.
    input: &'a Path,
    attempt_folder: &'a Path,
    /// Where the user chose to save, with a link there followed.
    target: PathBuf,
}

/// Saves to the same destination take turns. An aborted attempt's blocking
/// save keeps writing until it notices, then removes what it wrote; a retry
/// that started writing the same file meanwhile would lose it.
fn destination_lock(destination: &Path) -> Arc<tokio::sync::Mutex<()>> {
    // Process-wide: the destination is a file on this device, whichever
    // account saves to it.
    static LOCKS: LazyLock<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>> =
        LazyLock::new(Mutex::default);
    let mut locks = LOCKS.lock().unwrap_or_else(PoisonError::into_inner);
    locks.retain(|_, lock| Arc::strong_count(lock) > 1);
    locks.entry(destination.to_owned()).or_default().clone()
}

/// For failures writing where the user chose to save.
fn destination_failure(error: &std::io::Error) -> TransferFailure {
    match error.kind() {
        ErrorKind::StorageFull | ErrorKind::QuotaExceeded => TransferFailure::StorageFull,
        ErrorKind::PermissionDenied
        | ErrorKind::ReadOnlyFilesystem
        | ErrorKind::NotFound
        | ErrorKind::IsADirectory => TransferFailure::SaveDenied,
        _ => TransferFailure::Unknown,
    }
}

/// A file the save put at the destination, removed again on drop unless the
/// download completed: a cancelled or failed save must not leave a file
/// that looks like the real one. One that replaced the user's file stays, as
/// what it replaced is gone either way.
pub(super) struct SavedFile {
    path: Option<PathBuf>,
    /// Released only after the drop removed the file.
    _turn: OwnedMutexGuard<()>,
}

impl SavedFile {
    fn at(path: PathBuf, replaced_a_file: bool, turn: OwnedMutexGuard<()>) -> Self {
        Self {
            path: (!replaced_a_file).then_some(path),
            _turn: turn,
        }
    }

    fn keep(mut self) {
        self.path = None;
    }
}

impl Drop for SavedFile {
    fn drop(&mut self) {
        if let Some(path) = self.path.take() {
            let _ = std::fs::remove_file(path);
        }
    }
}

/// The temporary folder of one attempt, removed with everything in it once
/// the attempt and any blocking work it started let go of it.
struct AttemptFolder {
    path: PathBuf,
}

impl AttemptFolder {
    fn create(path: &Path) -> std::io::Result<Self> {
        let _ = std::fs::remove_dir_all(path);
        create_private_folder(path)?;
        Ok(Self {
            path: path.to_owned(),
        })
    }
}

impl Drop for AttemptFolder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

#[cfg(test)]
#[path = "downloads_tests.rs"]
mod tests;
