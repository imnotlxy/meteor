//! Saves a message's file to where the user chose, in steps that report
//! their progress: download into a private temporary folder, decrypt there
//! if the file is encrypted, then write it to the destination.
//!
//! The destination is written in place rather than renamed into: a path the
//! XDG document portal handed out grants access to that one file, not to a
//! folder that could hold a temporary sibling.

use crate::client::rooms::lookup::known_room;
use crate::client::{
    media::transfers::{self, Outcome, Step, TransferError},
    session::lifecycle::{app_data_dir, current_client},
    session::validity::{SessionValidity, classify_refresh_error},
};
use crate::dto::{TransferFailure, TransferPhase};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client, RefreshTokenError,
    encryption::MediaEncryptionInfo,
    reqwest::{Response, StatusCode},
    ruma::{
        OwnedMxcUri,
        api::{
            Metadata, client::authenticated_media::get_content, error::ErrorKind as ApiErrorKind,
        },
        events::room::MediaSource,
    },
};
use matrix_sdk_crypto::AttachmentDecryptor;
use once_cell::sync::Lazy;
use serde::Deserialize;
use std::{
    collections::HashMap,
    fs::File,
    io::{BufReader, ErrorKind, Read, Write},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::{io::AsyncWriteExt, sync::OwnedMutexGuard, time::Duration};

/// A download that receives nothing for this long has stalled.
const IDLE_TIMEOUT: Duration = Duration::from_secs(60);
/// Replaces the client's per-request timeout, which would cut off any large
/// download; [`IDLE_TIMEOUT`] catches the stalled ones instead.
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(24 * 60 * 60);
const COPY_CHUNK_SIZE: usize = 256 * 1024;
const TEMPORARY_FOLDER: &str = "transfers";

/// Slows down writing the destination, so a test can act while it runs.
#[cfg(test)]
pub(in crate::client) static SAVE_CHUNK_PAUSE_MS: AtomicU64 = AtomicU64::new(0);

pub(in crate::client) struct DownloadRequest {
    /// As Dart sent it, so Dart can find the download of a message again.
    pub media_source: String,
    pub source: MediaSource,
    pub destination: PathBuf,
    pub file_name: String,
    /// The size the message declares, the total to show when the server
    /// sends no length, as chunked responses do.
    pub declared_size: Option<u64>,
    /// Holds a folder per attempt, removed when the attempt ends.
    pub temporary_root: PathBuf,
}

/// Starts saving a message's file to `destination_path` and returns the id
/// of the transfer that reports on it.
pub async fn start_file_download(
    room_id: &str,
    media_source: String,
    destination_path: String,
    file_name: String,
    declared_size: Option<u64>,
) -> HubResult<String> {
    let client = current_client().await?;
    let room_id = known_room(&client, room_id)?.room_id().to_owned();
    let source = serde_json::from_str::<MediaSource>(&media_source)
        .map_err(|error| HubError::invalid(format!("Invalid file source: {error}")))?;
    if destination_path.is_empty() {
        return Err(HubError::invalid("Invalid save location"));
    }
    let id = next_download_id();
    transfers::track_download(
        id.clone(),
        client,
        room_id,
        Arc::new(DownloadRequest {
            media_source,
            source,
            destination: PathBuf::from(destination_path),
            file_name,
            declared_size: declared_size.filter(|size| *size > 0),
            temporary_root: temporary_root(),
        }),
    )?;
    Ok(id)
}

fn next_download_id() -> String {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    format!("download:{}", NEXT.fetch_add(1, Ordering::Relaxed))
}

fn temporary_root() -> PathBuf {
    app_data_dir().join(TEMPORARY_FOLDER)
}

/// Leftovers of downloads that were running when the app last quit.
pub(in crate::client) fn remove_stale_temporary_files() {
    let _ = std::fs::remove_dir_all(temporary_root());
}

pub(in crate::client) enum DownloadError {
    /// Cancelled, or replaced by a retry: whoever stopped it reported that.
    Stopped,
    Failed(TransferError),
}

impl From<TransferError> for DownloadError {
    fn from(error: TransferError) -> Self {
        Self::Failed(error)
    }
}

/// Runs one attempt of a download until it completes, fails or is stopped.
/// Dropping it midway, as aborting the task does, removes its partial files.
pub(in crate::client) async fn run(
    id: String,
    attempt: u32,
    client: Arc<Client>,
    request: Arc<DownloadRequest>,
) {
    let saved = download(&id, attempt, &client, &request).await;
    match saved {
        Ok(destination) => {
            if matches!(
                transfers::update(&id, Some(attempt), Step::Complete),
                Some((Outcome::Changed, TransferPhase::Completed))
            ) {
                destination.keep();
            }
        }
        Err(DownloadError::Stopped) => {}
        Err(DownloadError::Failed(error)) => {
            transfers::update(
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

/// Reports progress, and tells the attempt to stop once it no longer counts.
fn report(id: &str, attempt: u32, step: Step) -> Result<(), DownloadError> {
    match transfers::update(id, Some(attempt), step) {
        Some((_, phase)) if !phase.is_final() && transfers::is_current_attempt(id, attempt) => {
            Ok(())
        }
        _ => Err(DownloadError::Stopped),
    }
}

async fn download(
    id: &str,
    attempt: u32,
    client: &Client,
    request: &DownloadRequest,
) -> Result<SavedFile, DownloadError> {
    let folder = Arc::new(
        AttemptFolder::create(&request.temporary_root, id, attempt).map_err(|error| {
            TransferError::new(
                local_failure(&error),
                format!("Could not prepare the download: {error}"),
            )
        })?,
    );
    let downloaded = folder.path.join("download");
    fetch(
        client,
        &request.source,
        request.declared_size,
        &downloaded,
        |step| report(id, attempt, step),
    )
    .await?;

    let plain = match &request.source {
        MediaSource::Plain(_) => downloaded,
        MediaSource::Encrypted(file) => {
            let decrypted = folder.path.join("decrypted");
            let info = file.as_ref().clone().into();
            let (id, input, output, folder) = (
                id.to_owned(),
                downloaded.clone(),
                decrypted.clone(),
                folder.clone(),
            );
            run_blocking(move || {
                let _folder = folder;
                decrypt(&input, &output, info, |step| report(&id, attempt, step))
            })
            .await?;
            let _ = std::fs::remove_file(&downloaded);
            decrypted
        }
    };

    let (id, destination) = (id.to_owned(), request.destination.clone());
    let turn = destination_lock(&destination).lock_owned().await;
    run_blocking(move || {
        let _folder = folder;
        save(&id, attempt, &plain, destination, turn)
    })
    .await
}

/// Saves to the same destination take turns. An aborted attempt's blocking
/// save keeps writing until it notices, then removes what it wrote; a retry
/// that started writing the same file meanwhile would lose it.
fn destination_lock(destination: &Path) -> Arc<tokio::sync::Mutex<()>> {
    // Process-wide: the destination is a file on this device, whichever
    // account saves to it.
    static LOCKS: Lazy<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>> =
        Lazy::new(Mutex::default);
    let mut locks = LOCKS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    locks.retain(|_, lock| Arc::strong_count(lock) > 1);
    locks.entry(destination.to_owned()).or_default().clone()
}

async fn run_blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, DownloadError> + Send + 'static,
) -> Result<T, DownloadError> {
    tokio::task::spawn_blocking(work).await.map_err(|error| {
        DownloadError::Failed(TransferError::new(
            TransferFailure::Unknown,
            format!("The download stopped unexpectedly: {error}"),
        ))
    })?
}

/// Downloads the media at `source` to `path` as the server stores it, still
/// encrypted if it is. `report` hears of the progress and can stop it.
pub(in crate::client) async fn fetch(
    client: &Client,
    source: &MediaSource,
    declared_size: Option<u64>,
    path: &Path,
    mut report: impl FnMut(Step) -> Result<(), DownloadError>,
) -> Result<(), DownloadError> {
    let uri = match source {
        MediaSource::Plain(uri) => uri,
        MediaSource::Encrypted(file) => &file.url,
    };
    let url = download_url(client, uri).await?;
    report(Step::Progress {
        phase: TransferPhase::Downloading,
        transferred: 0,
        total: None,
    })?;
    let mut response = send_download_request(client, &url).await?;
    let status = response.status();
    if !status.is_success() {
        return Err(TransferError::new(
            status_failure(status),
            format!("Download failed: the server answered {status}"),
        )
        .into());
    }
    let content_length = response.content_length();
    let expected = content_length.or(declared_size);
    // Lets `report` refuse a body it knows to be too large before any of it
    // arrives.
    report(Step::Progress {
        phase: TransferPhase::Downloading,
        transferred: 0,
        total: expected,
    })?;
    let mut file = tokio::fs::File::from_std(create_private_file(path).map_err(|error| {
        TransferError::new(
            local_failure(&error),
            format!("Could not store the download: {error}"),
        )
    })?);
    let mut transferred = 0u64;
    loop {
        let chunk = tokio::time::timeout(IDLE_TIMEOUT, response.chunk())
            .await
            .map_err(|error| TransferError::from_error("Download stalled", &error))?
            .map_err(|error| TransferError::from_error("Download failed", &error))?;
        let Some(chunk) = chunk else {
            break;
        };
        file.write_all(&chunk).await.map_err(|error| {
            TransferError::new(
                local_failure(&error),
                format!("Could not store the download: {error}"),
            )
        })?;
        transferred += chunk.len() as u64;
        report(Step::Progress {
            phase: TransferPhase::Downloading,
            transferred,
            // A declared size can be wrong; past it, the size is unknown.
            total: expected.filter(|total| transferred <= *total),
        })?;
    }
    file.flush().await.map_err(|error| {
        TransferError::new(
            local_failure(&error),
            format!("Could not store the download: {error}"),
        )
    })?;
    if content_length.is_some_and(|total| total != transferred) {
        return Err(TransferError::new(
            TransferFailure::Network,
            "Download failed: the connection closed early",
        )
        .into());
    }
    Ok(())
}

/// Sends the request the way the SDK sends its own: once the server rejects
/// the access token as unknown, the token is refreshed and the request sent
/// once more with the new one.
async fn send_download_request(client: &Client, url: &str) -> Result<Response, DownloadError> {
    let sent_token = client.access_token();
    let response = send_with_token(client, url, sent_token.as_deref()).await?;
    if response.status() != StatusCode::UNAUTHORIZED {
        return Ok(response);
    }
    refresh_rejected_token(client, response, sent_token.as_deref()).await?;
    let response = send_with_token(client, url, client.access_token().as_deref()).await?;
    if response.status() == StatusCode::UNAUTHORIZED {
        return Err(signed_out().into());
    }
    Ok(response)
}

/// Answers a `401` to a request sent with `sent_token`: afterwards the client
/// holds a token worth sending the request with again, or this says why not.
pub(super) async fn refresh_rejected_token(
    client: &Client,
    response: Response,
    sent_token: Option<&str>,
) -> Result<(), TransferError> {
    if !rejects_token_as_unknown(response).await? {
        return Err(signed_out());
    }
    // Another request may have refreshed the token since this one was sent;
    // refreshing again would only replace a token that works.
    if client.access_token().as_deref() == sent_token {
        client
            .refresh_access_token()
            .await
            .map_err(|error| refresh_failure(&error))?;
    }
    Ok(())
}

async fn send_with_token(
    client: &Client,
    url: &str,
    access_token: Option<&str>,
) -> Result<Response, DownloadError> {
    let mut request = client.http_client().get(url).timeout(DOWNLOAD_TIMEOUT);
    if let Some(access_token) = access_token {
        request = request.bearer_auth(access_token);
    }
    Ok(request
        .send()
        .await
        .map_err(|error| TransferError::from_error("Download failed", &error))?)
}

/// `M_UNKNOWN_TOKEN` is the one rejection a token refresh can fix; any other
/// Matrix error on a `401`, such as a missing token, means there is no
/// session to refresh. A body that cannot be read or is no Matrix error says
/// nothing about the session, so it fails the download as it is.
async fn rejects_token_as_unknown(mut response: Response) -> Result<bool, TransferError> {
    #[derive(Deserialize)]
    struct ErrorBody {
        #[serde(flatten)]
        kind: ApiErrorKind,
    }
    let mut body = Vec::new();
    while let Some(chunk) = tokio::time::timeout(IDLE_TIMEOUT, response.chunk())
        .await
        .map_err(|error| TransferError::from_error("Transfer stalled", &error))?
        .map_err(|error| TransferError::from_error("Transfer failed", &error))?
    {
        body.extend_from_slice(&chunk);
    }
    let body = serde_json::from_slice::<ErrorBody>(&body).map_err(|_| {
        TransferError::new(
            TransferFailure::Server,
            "Transfer failed: the server answered 401 without a Matrix error",
        )
    })?;
    Ok(matches!(body.kind, ApiErrorKind::UnknownToken(_)))
}

fn refresh_failure(error: &RefreshTokenError) -> TransferError {
    match classify_refresh_error(error) {
        SessionValidity::Invalid => signed_out(),
        SessionValidity::Kept => TransferError::from_error("Could not refresh the session", error),
    }
}

pub(super) fn signed_out() -> TransferError {
    TransferError::new(
        TransferFailure::SignedOut,
        "Transfer failed: the server no longer accepts this session",
    )
}

/// The authenticated media endpoint when the server has it, like the SDK.
async fn download_url(client: &Client, uri: &OwnedMxcUri) -> Result<String, DownloadError> {
    let (server_name, media_id) = uri.parts().map_err(|error| {
        TransferError::new(
            TransferFailure::NotFound,
            format!("Invalid media address: {error}"),
        )
    })?;
    let supported_versions = client
        .supported_versions()
        .await
        .map_err(|error| TransferError::from_error("Download failed", &error))?;
    let path = if get_content::v1::Request::PATH_BUILDER.is_supported(&supported_versions) {
        format!("_matrix/client/v1/media/download/{server_name}/{media_id}")
    } else {
        format!("_matrix/media/v3/download/{server_name}/{media_id}")
    };
    let homeserver = client.homeserver();
    let base = homeserver.as_str().trim_end_matches('/');
    Ok(format!("{base}/{path}"))
}

pub(super) fn status_failure(status: StatusCode) -> TransferFailure {
    match status {
        StatusCode::NOT_FOUND => TransferFailure::NotFound,
        StatusCode::FORBIDDEN => TransferFailure::Forbidden,
        StatusCode::TOO_MANY_REQUESTS => TransferFailure::RateLimited,
        StatusCode::PAYLOAD_TOO_LARGE => TransferFailure::TooLarge,
        status if status.is_server_error() => TransferFailure::Server,
        _ => TransferFailure::Unknown,
    }
}

/// For failures of the app's own files, where running out of space is the
/// one cause worth telling apart.
fn local_failure(error: &std::io::Error) -> TransferFailure {
    match error.kind() {
        ErrorKind::StorageFull | ErrorKind::QuotaExceeded => TransferFailure::StorageFull,
        _ => TransferFailure::Unknown,
    }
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

/// Creates a file only this user can read, failing if `path` exists. Even a
/// symbolic link there stops it, so nothing planted can redirect the write.
pub(in crate::client) fn create_private_file(path: &Path) -> std::io::Result<File> {
    let mut options = File::options();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

/// Decrypts the downloaded `input` into `output`, reporting like [`fetch`].
pub(in crate::client) fn decrypt(
    input: &Path,
    output: &Path,
    info: MediaEncryptionInfo,
    mut report: impl FnMut(Step) -> Result<(), DownloadError>,
) -> Result<(), DownloadError> {
    let store_error = |error: std::io::Error| {
        TransferError::new(
            local_failure(&error),
            format!("Could not decrypt the download: {error}"),
        )
    };
    let input_file = File::open(input).map_err(store_error)?;
    let total = input_file.metadata().map_err(store_error)?.len();
    let mut reader = BufReader::new(input_file);
    let mut decryptor = AttachmentDecryptor::new(&mut reader, info).map_err(|error| {
        TransferError::new(
            TransferFailure::Decryption,
            format!("Could not decrypt the download: {error}"),
        )
    })?;
    let mut writer = create_private_file(output).map_err(store_error)?;
    let progress = |transferred| Step::Progress {
        phase: TransferPhase::Decrypting,
        transferred,
        total: Some(total),
    };
    report(progress(0))?;
    let mut buffer = vec![0u8; COPY_CHUNK_SIZE];
    let mut transferred = 0u64;
    loop {
        // Reading only fails on a hash mismatch at the end: the input is a
        // local file that was just written.
        let read = decryptor.read(&mut buffer).map_err(|error| {
            TransferError::new(
                TransferFailure::Decryption,
                format!("Could not decrypt the download: {error}"),
            )
        })?;
        if read == 0 {
            break;
        }
        writer.write_all(&buffer[..read]).map_err(store_error)?;
        transferred += read as u64;
        report(progress(transferred))?;
    }
    writer.sync_all().map_err(store_error)?;
    Ok(())
}

fn save(
    id: &str,
    attempt: u32,
    input: &Path,
    destination: PathBuf,
    turn: OwnedMutexGuard<()>,
) -> Result<SavedFile, DownloadError> {
    let read_error = |error: std::io::Error| {
        TransferError::new(
            local_failure(&error),
            format!("Could not read the download: {error}"),
        )
    };
    let write_error = |error: std::io::Error| {
        TransferError::new(
            destination_failure(&error),
            format!("Could not save the file: {error}"),
        )
    };
    let mut reader = File::open(input).map_err(read_error)?;
    let total = reader.metadata().map_err(read_error)?.len();
    let progress = |transferred| Step::Progress {
        phase: TransferPhase::Saving,
        transferred,
        total: Some(total),
    };
    report(id, attempt, progress(0))?;
    let mut writer = File::create(&destination).map_err(write_error)?;
    let saved = SavedFile::new(destination, turn);
    let mut buffer = vec![0u8; COPY_CHUNK_SIZE];
    let mut transferred = 0u64;
    loop {
        let read = reader.read(&mut buffer).map_err(read_error)?;
        if read == 0 {
            break;
        }
        writer.write_all(&buffer[..read]).map_err(write_error)?;
        transferred += read as u64;
        #[cfg(test)]
        std::thread::sleep(Duration::from_millis(
            SAVE_CHUNK_PAUSE_MS.load(Ordering::Relaxed),
        ));
        report(id, attempt, progress(transferred))?;
    }
    writer.sync_all().map_err(write_error)?;
    Ok(saved)
}

/// A file written to the destination, removed again on drop unless the
/// download completed: a cancelled or failed save must not leave a
/// truncated file that looks like the real one.
pub(in crate::client) struct SavedFile {
    path: Option<PathBuf>,
    /// Released only after the drop removed the file.
    _turn: OwnedMutexGuard<()>,
}

impl SavedFile {
    fn new(path: PathBuf, turn: OwnedMutexGuard<()>) -> Self {
        Self {
            path: Some(path),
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
    fn create(root: &Path, id: &str, attempt: u32) -> std::io::Result<Self> {
        let name: String = id
            .chars()
            .map(|character| {
                if character.is_ascii_alphanumeric() {
                    character
                } else {
                    '-'
                }
            })
            .collect();
        let path = root.join(format!("{name}-{attempt}"));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path)?;
        Ok(Self { path })
    }
}

impl Drop for AttemptFolder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}
