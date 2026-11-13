//! Fetching media from the homeserver: which endpoint, and streaming the body
//! to a file, resuming what an earlier attempt left there. Decrypting comes
//! after that and streams too, so a file of any size passes through memory a
//! chunk at a time.

use super::{
    disk_cache::create_private_file,
    memory_budget::{MemoryBudget, Reservation},
    transfers::{Step, TransferError},
};
use crate::accounts::AccountTasks;
use futures_util::{Stream, StreamExt, stream};
use http::{StatusCode, header};
use matrix_sdk_crypto::{AttachmentDecryptor, MediaEncryptionInfo};
use meteor_dto::{TransferFailure, TransferPhase};
use meteor_net::{Net, NetError, Retry};
use reqwest::{Response, Url};
use ruma::{
    MxcUri,
    api::{Metadata, client::authenticated_media::get_content, error::ErrorKind as ApiErrorKind},
    events::room::MediaSource,
};
use std::{
    collections::BTreeSet,
    fs::File,
    io::{BufReader, ErrorKind, Read, Write},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::{
    io::{AsyncWrite, AsyncWriteExt},
    time::Duration,
};

/// A download that receives nothing for this long has stalled.
pub(crate) const IDLE_TIMEOUT: Duration = Duration::from_secs(60);
/// Replaces the client's timeout, which would cut off any large body;
/// [`IDLE_TIMEOUT`] catches the stalled ones instead.
pub(crate) const NO_TIMEOUT: Duration = Duration::MAX;
pub(super) const COPY_CHUNK_SIZE: usize = 256 * 1024;

pub(super) enum DownloadError {
    /// Cancelled, or replaced by a retry: whoever stopped it reported that.
    Stopped,
    Failed(TransferError),
}

impl From<TransferError> for DownloadError {
    fn from(error: TransferError) -> Self {
        Self::Failed(error)
    }
}

/// What to ask the server for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Copy {
    File,
    Thumbnail {
        width: u32,
        height: u32,
        animated: bool,
    },
}

pub(super) fn uri_of(source: &MediaSource) -> &MxcUri {
    match source {
        MediaSource::Plain(uri) => uri,
        MediaSource::Encrypted(file) => &file.url,
    }
}

/// The authenticated media endpoint when the server has it, or else the old
/// one, which servers that have the former may have turned off.
pub(super) async fn media_url(net: &Net, uri: &MxcUri, copy: Copy) -> Result<Url, TransferError> {
    let (server_name, media_id) = uri.parts().map_err(|error| {
        TransferError::new(
            TransferFailure::NotFound,
            format!("Invalid media address: {error}"),
        )
    })?;
    let versions = net
        .supported_versions()
        .await
        .map_err(|error| TransferError::from_net("Download failed", &error))?;
    let prefix: &[&str] = if get_content::v1::Request::PATH_BUILDER.is_supported(&versions) {
        &["_matrix", "client", "v1", "media"]
    } else {
        &["_matrix", "media", "v3"]
    };
    let action = match copy {
        Copy::File => "download",
        Copy::Thumbnail { .. } => "thumbnail",
    };
    let mut url = net.homeserver().clone();
    url.path_segments_mut()
        .map_err(|()| TransferError::new(TransferFailure::Invalid, "Invalid homeserver address"))?
        .pop_if_empty()
        .extend(prefix)
        .push(action)
        .push(server_name.as_str())
        .push(media_id);
    if let Copy::Thumbnail {
        width,
        height,
        animated,
    } = copy
    {
        let mut query = url.query_pairs_mut();
        query
            .append_pair("width", &width.to_string())
            .append_pair("height", &height.to_string())
            .append_pair("method", "scale");
        if animated {
            query.append_pair("animated", "true");
        }
    }
    Ok(url)
}

/// Compressed bodies are not what ranges count in.
fn get(client: &reqwest::Client, url: &Url, token: Option<&str>) -> reqwest::RequestBuilder {
    get_within_client_timeout(client, url, token).timeout(NO_TIMEOUT)
}

fn get_within_client_timeout(
    client: &reqwest::Client,
    url: &Url,
    token: Option<&str>,
) -> reqwest::RequestBuilder {
    let request = client
        .get(url.clone())
        .header(header::ACCEPT_ENCODING, "identity");
    match token {
        Some(token) => request.bearer_auth(token),
        None => request,
    }
}

/// The part of a file an answer holds.
struct Body {
    response: Response,
    /// Where in the file it starts.
    offset: u64,
    /// The size of the whole file, if the answer says.
    total: Option<u64>,
}

/// Asks for what a file holding `held` bytes still lacks. A partial file ends
/// on a byte boundary of the body and media never changes under its address,
/// so whatever the server sends from there on fits; a server that can't sends
/// the whole file instead, which replaces what is there.
async fn open(net: &Net, url: &Url, held: u64) -> Result<Body, NetError> {
    if held > 0 {
        let answer = net
            .send_streamed(Retry::Once, |client, token| {
                get(client, url, token).header(header::RANGE, format!("bytes={held}-"))
            })
            .await;
        match answer {
            Ok(response) if response.status() != StatusCode::PARTIAL_CONTENT => {
                return Ok(whole(response));
            }
            Ok(response) => {
                if let Some(total) = range_total(&response, held) {
                    return Ok(Body {
                        response,
                        offset: held,
                        total,
                    });
                }
            }
            // Past the end of the file: what is there is none of it to keep.
            Err(error) if error.status() == Some(StatusCode::RANGE_NOT_SATISFIABLE) => {}
            Err(error) => return Err(error),
        }
    }
    let response = net
        .send_streamed(Retry::Once, |client, token| get(client, url, token))
        .await?;
    Ok(whole(response))
}

fn whole(response: Response) -> Body {
    Body {
        total: response.content_length(),
        response,
        offset: 0,
    }
}

/// The size of the whole file, known or not, if `response` starts at `offset`.
fn range_total(response: &Response, offset: u64) -> Option<Option<u64>> {
    let range = response
        .headers()
        .get(header::CONTENT_RANGE)?
        .to_str()
        .ok()?;
    let (span, total) = range.strip_prefix("bytes ")?.split_once('/')?;
    let (start, _end) = span.split_once('-')?;
    (start.parse::<u64>().ok()? == offset).then(|| {
        total
            .parse()
            .ok()
            .or_else(|| Some(offset + response.content_length()?))
    })
}

fn local_error(context: &str, error: &std::io::Error) -> TransferError {
    TransferError::new(local_failure(error), format!("{context}: {error}"))
}

/// For failures of the app's own files, where running out of space is the
/// one cause worth telling apart.
pub(super) fn local_failure(error: &std::io::Error) -> TransferFailure {
    match error.kind() {
        ErrorKind::StorageFull | ErrorKind::QuotaExceeded => TransferFailure::StorageFull,
        _ => TransferFailure::Unknown,
    }
}

/// Downloads the media at `source` to `path` as the server stores it, still
/// encrypted if it is, carrying on from what `path` already holds. What it got
/// stays there when it fails, for the next attempt. `report` hears of the
/// progress and can stop it, and `room` is asked before every write.
pub(super) async fn fetch(
    net: &Net,
    tasks: &AccountTasks,
    source: &MediaSource,
    declared_size: Option<u64>,
    places: &FetchPlaces<'_>,
    report: impl FnMut(Step) -> Result<(), DownloadError>,
    room: &mut impl Room,
) -> Result<(), DownloadError> {
    let url = media_url(net, uri_of(source), Copy::File).await?;
    let partial = places.partial.to_owned();
    let (working, held) = blocking(tasks, move || WorkingFile::taking_over(&partial)).await?;
    let working = Arc::new(working);
    let received = receive(
        net,
        tasks,
        &url,
        declared_size,
        &working,
        held,
        report,
        room,
    )
    .await;
    if matches!(received, Err(DownloadError::Stopped)) {
        return received;
    }
    let target = match received {
        Ok(()) => places.finished,
        Err(_) => places.partial,
    }
    .to_owned();
    let published = blocking(tasks, move || working.publish_as(&target)).await?;
    received?;
    published.map_err(|error| store_error(&error).into())
}

/// Where a fetch finds and leaves its file.
pub(super) struct FetchPlaces<'a> {
    /// What the last attempt got, and where a failed one leaves its part for
    /// the next. A dropped attempt may still publish here, which does no harm
    /// as all of it is the start of the file.
    pub(super) partial: &'a Path,
    /// Only ever receives the whole file.
    pub(super) finished: &'a Path,
}

/// Runs `work` for as long as the account does, which then waits for it.
async fn blocking<T: Send + 'static>(
    tasks: &AccountTasks,
    work: impl FnOnce() -> T + Send + 'static,
) -> Result<T, DownloadError> {
    tasks.run_blocking(work).await.ok_or(DownloadError::Stopped)
}

#[allow(clippy::too_many_arguments)]
async fn receive(
    net: &Net,
    tasks: &AccountTasks,
    url: &Url,
    declared_size: Option<u64>,
    working: &Arc<WorkingFile>,
    held: u64,
    mut report: impl FnMut(Step) -> Result<(), DownloadError>,
    room: &mut impl Room,
) -> Result<(), DownloadError> {
    report(progress(held, None))?;
    let Body {
        mut response,
        offset,
        total,
    } = open(net, url, held)
        .await
        .map_err(|error| TransferError::from_net("Download failed", &error))?;
    let expected = total.or(declared_size);
    // Lets `report` refuse a body it knows to be too large before any of it
    // arrives.
    report(progress(offset, expected))?;
    let opening = working.clone();
    let mut file = tokio::fs::File::from_std(
        blocking(tasks, move || opening.open_at(offset))
            .await?
            .map_err(|error| store_error(&error))?,
    );
    // A declared size can be wrong; past it, the size is unknown.
    let known = |length: u64| expected.filter(|total| length <= *total);
    let transferred = write_chunks(
        &mut file,
        std::pin::pin!(chunks_of(&mut response)),
        offset,
        expected,
        room,
        |length| report(progress(length, known(length))),
    )
    .await?;
    if total.is_some_and(|total| total != transferred) {
        return Err(TransferError::new(
            TransferFailure::Network,
            "Download failed: the connection closed early",
        )
        .into());
    }
    Ok(())
}

fn store_error(error: &std::io::Error) -> TransferError {
    local_error("Could not store the download", error)
}

fn chunks_of(response: &mut Response) -> impl Stream<Item = Result<bytes::Bytes, TransferError>> {
    stream::try_unfold(response, async |response| {
        let chunk = next_chunk(response).await?;
        Ok(chunk.map(|chunk| (chunk, response)))
    })
}

/// Where a fetch writes, which may have to make room for what it writes
/// first.
pub(super) trait Room: Send {
    /// Before the file grows to `length` bytes, of `total` if that is known.
    fn before_writing(
        &mut self,
        length: u64,
        total: Option<u64>,
    ) -> impl Future<Output = Result<(), DownloadError>> + Send;
}

/// For a file outside of any budget.
pub(super) struct Unbounded;

impl Room for Unbounded {
    async fn before_writing(&mut self, _: u64, _: Option<u64>) -> Result<(), DownloadError> {
        Ok(())
    }
}

/// Writes `chunks` to a file `start` bytes long until they end or fail, and
/// says how long the file got. `room` hears of every chunk before it is
/// written, `written` of the length the file got to after. The
/// writes of a `tokio::fs::File` land in the background, even after it is
/// dropped, so they all have to be in however this ends: the next attempt
/// goes on from the length of the file, and a write landing after that
/// misplaces what follows.
async fn write_chunks(
    file: &mut (impl AsyncWrite + Unpin),
    mut chunks: impl Stream<Item = Result<bytes::Bytes, TransferError>> + Unpin,
    start: u64,
    expected: Option<u64>,
    room: &mut impl Room,
    mut written: impl FnMut(u64) -> Result<(), DownloadError>,
) -> Result<u64, DownloadError> {
    let mut length = start;
    let mut outcome = Ok(());
    while let Some(chunk) = chunks.next().await {
        let added = match chunk {
            Ok(chunk) => write_chunk(file, &chunk, length, expected, room).await,
            Err(error) => Err(error.into()),
        };
        outcome = added.and_then(|added| {
            length += added;
            written(length)
        });
        if outcome.is_err() {
            break;
        }
    }
    let landed = file.flush().await.map_err(|error| store_error(&error));
    outcome.and(landed.map_err(DownloadError::from))?;
    Ok(length)
}

async fn write_chunk(
    file: &mut (impl AsyncWrite + Unpin),
    chunk: &[u8],
    length: u64,
    expected: Option<u64>,
    room: &mut impl Room,
) -> Result<u64, DownloadError> {
    let added = chunk.len() as u64;
    let after = length + added;
    room.before_writing(after, expected.filter(|total| after <= *total))
        .await?;
    #[cfg(test)]
    crate::crypto::pause::at(WRITING_THE_DOWNLOAD).await;
    file.write_all(chunk)
        .await
        .map_err(|error| store_error(&error))?;
    Ok(added)
}

static WORKING_FILES: AtomicU64 = AtomicU64::new(0);

#[cfg(test)]
pub(super) const OPENING_THE_DOWNLOAD: &str = "media.download.open";
#[cfg(test)]
pub(super) const OPENED_THE_DOWNLOAD: &str = "media.download.opened";
#[cfg(test)]
pub(super) const WRITING_THE_DOWNLOAD: &str = "media.download.writing";

/// Copies `local` to `finished` the way a download gets there.
pub(super) fn copy_whole(local: &Path, finished: &Path) -> std::io::Result<()> {
    let working = WorkingFile::beside(finished);
    std::fs::copy(local, &working.path)?;
    working.publish_as(finished)
}

/// What one attempt writes to, under a name no other attempt uses. An attempt
/// that was dropped can't take back the blocking work it started, or the
/// writes of a file it let go of, so nothing of it may reach what a later
/// attempt works on. Holders of an `Arc` of this are that work: the file goes
/// with the last of them, unless it was published.
struct WorkingFile {
    path: PathBuf,
}

impl WorkingFile {
    fn beside(target: &Path) -> Self {
        let attempt = WORKING_FILES.fetch_add(1, Ordering::Relaxed);
        let mut name = target.as_os_str().to_owned();
        // Holds all of `target`'s name, which is how the clean-up after an
        // earlier run knows it.
        name.push(format!(".{attempt}"));
        Self { path: name.into() }
    }

    /// Takes what the last attempt left out of the way of any other, and says
    /// how much it is.
    fn taking_over(partial: &Path) -> (Self, u64) {
        let working = Self::beside(partial);
        let held = std::fs::rename(partial, &working.path)
            .and_then(|()| std::fs::metadata(&working.path))
            .map_or(0, |metadata| metadata.len());
        (working, held)
    }

    /// The file to write at `offset`: what the last attempt got, or a new one.
    fn open_at(&self, offset: u64) -> std::io::Result<File> {
        #[cfg(test)]
        tokio::runtime::Handle::current().block_on(crate::crypto::pause::at(OPENING_THE_DOWNLOAD));
        let opened = self.opened_at(offset);
        #[cfg(test)]
        tokio::runtime::Handle::current().block_on(crate::crypto::pause::at(OPENED_THE_DOWNLOAD));
        opened
    }

    fn opened_at(&self, offset: u64) -> std::io::Result<File> {
        if offset > 0 {
            return File::options().append(true).open(&self.path);
        }
        match std::fs::remove_file(&self.path) {
            Err(error) if error.kind() != ErrorKind::NotFound => return Err(error),
            _ => {}
        }
        create_private_file(&self.path)
    }

    /// Hands what is in the file on. An attempt that failed before it got to
    /// the file has nothing to hand on.
    fn publish_as(&self, target: &Path) -> std::io::Result<()> {
        match std::fs::rename(&self.path, target) {
            Err(error) if error.kind() != ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        }
    }
}

impl Drop for WorkingFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

async fn next_chunk(response: &mut Response) -> Result<Option<bytes::Bytes>, TransferError> {
    tokio::time::timeout(IDLE_TIMEOUT, response.chunk())
        .await
        .map_err(|_| TransferError::new(TransferFailure::Timeout, "Download stalled"))?
        .map_err(|error| TransferError::from_net("Download failed", &error.into()))
}

/// Fetches what is small enough to hand over whole, waiting out rate limits
/// as someone is looking at the place it goes. Refuses with
/// [`TransferFailure::TooLarge`] what is larger than `limit`: as soon as the
/// server says so, or as soon as more arrived, whatever it said.
pub(super) async fn fetch_bytes_within(
    net: &Net,
    uri: &MxcUri,
    copy: Copy,
    limit: u64,
) -> Result<Vec<u8>, TransferError> {
    let mut response = respond(net, uri, copy, Attempts::WaitingOutRateLimits).await?;
    refuse_declared(&response, limit)?;
    read_within(&mut response, limit).await
}

/// How long a fetch keeps at it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Attempts {
    /// For what someone is looking at the place of.
    WaitingOutRateLimits,
    /// A rate limit, a lost connection, and an attempt that the client's
    /// limit for one attempt ends all fail it.
    One,
}

/// Like [`fetch_bytes_within`], first taking from `budget` what the body
/// will hold, `per_byte` times over for what the caller makes of it while
/// it keeps the reservation. A body that says its length takes that much,
/// one that does not all of `limit`.
pub(super) async fn fetch_bytes_reserving(
    net: &Net,
    uri: &MxcUri,
    copy: Copy,
    limit: u64,
    budget: &'static MemoryBudget,
    per_byte: u64,
    attempts: Attempts,
) -> Result<(Vec<u8>, Reservation), TransferError> {
    let mut response = respond(net, uri, copy, attempts).await?;
    refuse_declared(&response, limit)?;
    let expected = response.content_length().unwrap_or(limit);
    let reservation = budget.reserve(expected.saturating_mul(per_byte)).await;
    let bytes = read_within(&mut response, limit).await?;
    Ok((bytes, reservation))
}

async fn respond(
    net: &Net,
    uri: &MxcUri,
    copy: Copy,
    attempts: Attempts,
) -> Result<Response, TransferError> {
    let thumbnails = matches!(copy, Copy::Thumbnail { .. }).then(|| net.homeserver());
    if thumbnails.is_some_and(is_without_thumbnails) {
        return Err(TransferError::new(
            TransferFailure::Unsupported,
            "The server has no thumbnails",
        ));
    }
    let url = media_url(net, uri, copy).await?;
    let response = match attempts {
        Attempts::WaitingOutRateLimits => {
            net.send_streamed(Retry::RateLimits, |client, token| get(client, &url, token))
                .await
        }
        Attempts::One => {
            net.send_streamed(Retry::Once, |client, token| {
                get_within_client_timeout(client, &url, token)
            })
            .await
        }
    };
    response.map_err(|error| {
        // The answer of a server to a path it does not have, and not of the
        // endpoint about one picture.
        if let (Some(homeserver), Some(ApiErrorKind::Unrecognized)) = (thumbnails, error.api_kind())
        {
            WITHOUT_THUMBNAILS
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .insert(homeserver.clone());
        }
        TransferError::from_net("Download failed", &error)
    })
}

/// The servers that said they have no thumbnail endpoint. Asked again for
/// every picture they would say so every time, before each whole picture
/// that is fetched, or read from the cache, instead; so they are not asked
/// again for as long as the app runs.
static WITHOUT_THUMBNAILS: Mutex<BTreeSet<Url>> = Mutex::new(BTreeSet::new());

fn is_without_thumbnails(homeserver: &Url) -> bool {
    WITHOUT_THUMBNAILS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .contains(homeserver)
}

fn too_large() -> TransferError {
    TransferError::new(TransferFailure::TooLarge, "The download is too large")
}

fn refuse_declared(response: &Response, limit: u64) -> Result<(), TransferError> {
    match response.content_length() {
        Some(length) if length > limit => Err(too_large()),
        _ => Ok(()),
    }
}

/// Holds no more than `limit` at any time, also while the buffer grows: a
/// body of unknown length grows it the way a `Vec` would, but not past that.
async fn read_within(response: &mut Response, limit: u64) -> Result<Vec<u8>, TransferError> {
    let limit = usize::try_from(limit).unwrap_or(usize::MAX);
    let declared = response.content_length().unwrap_or(0) as usize;
    let mut bytes = Vec::with_capacity(declared.min(limit));
    while let Some(chunk) = next_chunk(response).await? {
        let needed = bytes.len() + chunk.len();
        if needed > limit {
            return Err(too_large());
        }
        if needed > bytes.capacity() {
            let grown = bytes.capacity().saturating_mul(2).clamp(needed, limit);
            bytes.reserve_exact(grown - bytes.len());
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

fn decryption_error(error: impl std::fmt::Display) -> TransferError {
    TransferError::new(
        TransferFailure::Decryption,
        format!("Could not decrypt the download: {error}"),
    )
}

/// Decrypts what [`fetch_bytes_within`] got, and checks its hash. The
/// plaintext is as long as the ciphertext.
pub(super) fn decrypt_bytes(
    bytes: &[u8],
    info: MediaEncryptionInfo,
) -> Result<Vec<u8>, TransferError> {
    let mut reader = bytes;
    let mut decryptor = AttachmentDecryptor::new(&mut reader, info).map_err(decryption_error)?;
    let mut plain = Vec::with_capacity(bytes.len());
    decryptor
        .read_to_end(&mut plain)
        .map_err(decryption_error)?;
    Ok(plain)
}

/// Decrypts the downloaded `input` into `output`, reporting like [`fetch`].
/// Whatever fails the hash leaves nothing to keep of `output`, which the
/// caller removes.
pub(super) fn decrypt(
    input: &Path,
    output: &Path,
    info: MediaEncryptionInfo,
    mut report: impl FnMut(Step) -> Result<(), DownloadError>,
) -> Result<(), DownloadError> {
    let store_error = |error: std::io::Error| local_error("Could not decrypt the download", &error);
    let input_file = File::open(input).map_err(store_error)?;
    let total = input_file.metadata().map_err(store_error)?.len();
    let mut reader = BufReader::new(input_file);
    let mut decryptor = AttachmentDecryptor::new(&mut reader, info).map_err(decryption_error)?;
    let _ = std::fs::remove_file(output);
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
        let read = decryptor.read(&mut buffer).map_err(decryption_error)?;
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

fn progress(transferred: u64, total: Option<u64>) -> Step {
    Step::Progress {
        phase: TransferPhase::Downloading,
        transferred,
        total,
    }
}

#[cfg(test)]
#[path = "fetch_tests.rs"]
mod tests;
