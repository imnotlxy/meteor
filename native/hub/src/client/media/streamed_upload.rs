//! Uploads of files too large to hold in memory, read from disk as they go.
//!
//! The SDK's send queue takes an attachment as one `Vec<u8>`, copies it into
//! its media store and reads it back whole to upload it, and its upload calls
//! only take whole buffers too. So a large file goes straight to the media
//! endpoint here, encrypted on the way in an encrypted room, and only its
//! message goes through the send queue. Until then the send queue knows
//! nothing of it, which costs what it stores: such an upload does not survive
//! a restart. [`PendingEcho`] stands in for its local echo.

use crate::client::{
    media::{
        download::{refresh_rejected_token, signed_out, status_failure},
        transfers::{self, Step, TransferError},
    },
    messages::{
        actions::{UploadRecipe, streamed_message_content, upload_streamed_thumbnail},
        send_queue::resume_delay,
    },
    session::registry::SessionLocal,
};
use crate::dto::{
    ChatMessageData, ChatMessageSendState, ChatVideoData, MessageContentKind, TransferFailure,
    TransferPhase, plain_chat_message,
};
use crate::error::{HubError, HubResult, is_transient};
use futures_util::stream;
use matrix_sdk::{
    Client, Room,
    config::RequestConfig,
    reqwest::{Body, Response, StatusCode, header::CONTENT_LENGTH},
    ruma::{
        MilliSecondsSinceUnixEpoch, OwnedMxcUri, OwnedRoomId, OwnedTransactionId, RoomId,
        TransactionId,
        api::{client::state::get_state_event_for_key, error::ErrorKind},
        events::{
            AnyMessageLikeEventContent, StateEventType, room::EncryptedFile, room::MediaSource,
        },
        serde::Raw,
    },
};
use matrix_sdk_crypto::{AttachmentEncryptor, MediaEncryptionInfo};
use serde::Deserialize;
use std::{
    fmt,
    fs::File,
    io::{self, Read},
    path::{Path, PathBuf},
    sync::Arc,
    sync::Mutex,
    time::SystemTime,
};
use tokio::{
    sync::{Semaphore, mpsc, oneshot, watch},
    time::Duration,
};

/// Below this the send queue's copies cost a few dozen megabytes at most, and
/// its queueing while offline and across restarts is worth keeping.
pub(in crate::client) const STREAMING_THRESHOLD: u64 = 32 << 20;
const CHUNK_SIZE: usize = 256 * 1024;
/// Bounds what an upload holds in memory, whatever the file's size: one
/// megabyte keeps the network fed while the disk catches up.
const CHUNKS_IN_FLIGHT: usize = 4;
/// No time limit: the client's timeout would cut off any large upload, and
/// a request has no `None` to lift it with, since leaving its timeout unset
/// falls back to the client's. A dead connection fails on its own once TCP
/// gives up on it.
const NO_TIMEOUT: Duration = Duration::MAX;
/// Every running upload ties up a thread of the blocking pool, a connection
/// and its chunks, and all of them share one uplink, so more at once would
/// finish none of them sooner. Two keep that uplink busy while one of them
/// waits for the server to answer.
const MAX_CONCURRENT_UPLOADS: usize = 2;

static UPLOAD_SLOTS: SessionLocal<Semaphore> =
    SessionLocal::new(|| Semaphore::new(MAX_CONCURRENT_UPLOADS));

/// Bytes read from attachments so far, for tests that an upload stopped.
#[cfg(test)]
pub(in crate::client) static BYTES_READ: std::sync::atomic::AtomicU64 =
    std::sync::atomic::AtomicU64::new(0);

/// What the file looked like when the user sent it. Every attempt must find
/// it the same, or the receiver would get something else than was sent.
#[derive(Clone, Debug, PartialEq)]
struct SourceFile {
    path: PathBuf,
    size: u64,
    modified: Option<SystemTime>,
}

impl SourceFile {
    fn inspect(path: &Path, size: u64) -> io::Result<Self> {
        let modified = std::fs::metadata(path)?.modified().ok();
        Ok(Self {
            path: path.to_owned(),
            size,
            modified,
        })
    }

    fn is_unchanged(&self, file: &File) -> io::Result<bool> {
        let metadata = file.metadata()?;
        Ok(metadata.len() == self.size && metadata.modified().ok() == self.modified)
    }
}

/// The file differs from the one the user sent, or is gone.
#[derive(Debug)]
struct SourceChanged;

impl fmt::Display for SourceChanged {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("the file changed before it was sent")
    }
}

impl std::error::Error for SourceChanged {}

/// Reads exactly the file the user sent, failing with [`SourceChanged`] on
/// anything else, so a file cut short or grown is never sent as if complete.
struct ExactFile<'a> {
    file: File,
    source: &'a SourceFile,
    remaining: u64,
}

impl ExactFile<'_> {
    fn changed() -> io::Error {
        io::Error::other(SourceChanged)
    }

    fn check_end(&mut self) -> io::Result<()> {
        let mut probe = [0u8; 1];
        if self.file.read(&mut probe)? != 0 || !self.source.is_unchanged(&self.file)? {
            return Err(Self::changed());
        }
        Ok(())
    }
}

impl Read for ExactFile<'_> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if self.remaining == 0 {
            self.check_end()?;
            return Ok(0);
        }
        let wanted = buffer
            .len()
            .min(usize::try_from(self.remaining).unwrap_or(usize::MAX));
        let read = self.file.read(&mut buffer[..wanted])?;
        if read == 0 {
            return Err(Self::changed());
        }
        self.remaining -= read as u64;
        #[cfg(test)]
        BYTES_READ.fetch_add(read as u64, std::sync::atomic::Ordering::Relaxed);
        Ok(read)
    }
}

#[derive(Debug)]
enum ReadFailure {
    /// Whoever consumed the chunks went away, which they report themselves.
    Stopped,
    Failed(io::Error),
}

type ChunkSender = mpsc::Sender<io::Result<Vec<u8>>>;

fn send_chunks(reader: &mut impl Read, chunks: &ChunkSender) -> Result<(), ReadFailure> {
    loop {
        let mut chunk = vec![0; CHUNK_SIZE];
        let read = match reader.read(&mut chunk) {
            Ok(read) => read,
            Err(error) => {
                let failure = io::Error::new(error.kind(), error.to_string());
                let _ = chunks.blocking_send(Err(failure));
                return Err(ReadFailure::Failed(error));
            }
        };
        if read == 0 {
            return Ok(());
        }
        chunk.truncate(read);
        chunks
            .blocking_send(Ok(chunk))
            .map_err(|_| ReadFailure::Stopped)?;
    }
}

/// Reads the file into `chunks`, encrypting it if asked to. Blocks whenever
/// the network falls behind, and stops once `chunks` is closed.
fn read_file(
    source: &SourceFile,
    encrypt: bool,
    chunks: &ChunkSender,
) -> Result<Option<MediaEncryptionInfo>, ReadFailure> {
    let file = File::open(&source.path).map_err(|error| {
        let failure = if error.kind() == io::ErrorKind::NotFound {
            ExactFile::changed()
        } else {
            error
        };
        let _ = chunks.blocking_send(Err(io::Error::other("the file cannot be read")));
        ReadFailure::Failed(failure)
    })?;
    let unchanged = source.is_unchanged(&file).map_err(ReadFailure::Failed)?;
    if !unchanged {
        let _ = chunks.blocking_send(Err(ExactFile::changed()));
        return Err(ReadFailure::Failed(ExactFile::changed()));
    }
    let mut reader = ExactFile {
        file,
        source,
        remaining: source.size,
    };
    if encrypt {
        let mut encryptor = AttachmentEncryptor::new(&mut reader);
        send_chunks(&mut encryptor, chunks)?;
        Ok(Some(encryptor.finish()))
    } else {
        send_chunks(&mut reader, chunks)?;
        Ok(None)
    }
}

/// An attempt that failed, and whether trying again by itself can help.
#[derive(Debug)]
pub(in crate::client) struct AttemptFailure {
    error: TransferError,
    is_recoverable: bool,
}

impl AttemptFailure {
    fn lasting(error: TransferError) -> Self {
        Self {
            error,
            is_recoverable: false,
        }
    }

    fn of_request(error: &matrix_sdk::reqwest::Error) -> Self {
        let error = TransferError::from_error("Upload failed", error);
        let is_recoverable = matches!(
            error.failure,
            TransferFailure::Network | TransferFailure::Timeout
        );
        Self {
            error,
            is_recoverable,
        }
    }

    fn of_status(status: StatusCode) -> Self {
        let failure = status_failure(status);
        Self {
            error: TransferError::new(failure, format!("Upload failed: the server said {status}")),
            is_recoverable: matches!(
                failure,
                TransferFailure::RateLimited | TransferFailure::Server
            ),
        }
    }

    fn of_encryption_query<E: std::error::Error + 'static>(error: &E) -> Self {
        Self {
            error: TransferError::from_error("Could not read the room encryption state", error),
            is_recoverable: is_transient(error),
        }
    }

    fn of_file(error: &io::Error) -> Self {
        let changed = error
            .get_ref()
            .is_some_and(|inner| inner.downcast_ref::<SourceChanged>().is_some());
        let failure = if changed {
            TransferFailure::FileChanged
        } else {
            TransferFailure::Unknown
        };
        Self::lasting(TransferError::new(
            failure,
            format!("Could not read the file: {error}"),
        ))
    }
}

impl From<TransferError> for AttemptFailure {
    fn from(error: TransferError) -> Self {
        Self::lasting(error)
    }
}

/// The server's answer to one pass over the file.
struct SentFile {
    response: Result<Response, matrix_sdk::reqwest::Error>,
    encryption: oneshot::Receiver<Result<Option<MediaEncryptionInfo>, ReadFailure>>,
}

/// Sends the file once. Everything `report` is told has left for the server,
/// which counts bytes of the file: encryption keeps its length.
async fn send_file(
    client: &Client,
    source: &SourceFile,
    mime_type: &mime::Mime,
    encrypt: bool,
    access_token: Option<&str>,
    report: &Arc<dyn Fn(u64) + Send + Sync>,
) -> SentFile {
    let (chunks, mut received) = mpsc::channel(CHUNKS_IN_FLIGHT);
    let (encryption_sender, encryption) = oneshot::channel();
    let reader_source = source.clone();
    tokio::task::spawn_blocking(move || {
        let _ = encryption_sender.send(read_file(&reader_source, encrypt, &chunks));
    });
    let report = report.clone();
    let mut sent = 0;
    let body = stream::poll_fn(move |context| {
        let chunk = received.poll_recv(context);
        if let std::task::Poll::Ready(Some(Ok(chunk))) = &chunk {
            sent += chunk.len() as u64;
            report(sent);
        }
        chunk
    });
    let content_type = if encrypt {
        mime::APPLICATION_OCTET_STREAM.essence_str().to_owned()
    } else {
        mime_type.essence_str().to_owned()
    };
    let homeserver = client.homeserver();
    let base = homeserver.as_str().trim_end_matches('/');
    let mut request = client
        .http_client()
        .post(format!("{base}/_matrix/media/v3/upload"))
        .timeout(NO_TIMEOUT)
        .header("Content-Type", content_type)
        // Without it the body would go out chunked, which not every proxy in
        // front of a homeserver accepts for uploads.
        .header(CONTENT_LENGTH, source.size)
        .body(Body::wrap_stream(body));
    if let Some(access_token) = access_token {
        request = request.bearer_auth(access_token);
    }
    SentFile {
        response: request.send().await,
        encryption,
    }
}

#[derive(Deserialize)]
struct UploadResponse {
    content_uri: OwnedMxcUri,
}

/// Why the server's answer was not an upload, preferring the file's own
/// failure: the request only failed because reading the file did.
fn failed_attempt(
    encryption: &mut oneshot::Receiver<Result<Option<MediaEncryptionInfo>, ReadFailure>>,
    otherwise: AttemptFailure,
) -> AttemptFailure {
    match encryption.try_recv() {
        Ok(Err(ReadFailure::Failed(error))) => AttemptFailure::of_file(&error),
        _ => otherwise,
    }
}

async fn finished_upload(
    response: Response,
    mut encryption: oneshot::Receiver<Result<Option<MediaEncryptionInfo>, ReadFailure>>,
) -> Result<MediaSource, AttemptFailure> {
    let status = response.status();
    if !status.is_success() {
        return Err(failed_attempt(
            &mut encryption,
            AttemptFailure::of_status(status),
        ));
    }
    let body = response
        .bytes()
        .await
        .map_err(|error| AttemptFailure::of_request(&error))?;
    let uri = serde_json::from_slice::<UploadResponse>(&body)
        .map_err(|error| {
            AttemptFailure::lasting(TransferError::new(
                TransferFailure::Server,
                format!("Upload failed: unexpected answer: {error}"),
            ))
        })?
        .content_uri;
    // The server answers after the last byte, so the reader is done.
    match encryption.await {
        Ok(Ok(Some(keys))) => Ok(MediaSource::Encrypted(Box::new(EncryptedFile::new(
            uri,
            keys.encryption_info,
            keys.hashes,
        )))),
        Ok(Ok(None)) => Ok(MediaSource::Plain(uri)),
        Ok(Err(ReadFailure::Failed(error))) => Err(AttemptFailure::of_file(&error)),
        Ok(Err(ReadFailure::Stopped)) | Err(_) => Err(AttemptFailure::lasting(TransferError::new(
            TransferFailure::Unknown,
            "Upload failed: reading the file stopped early",
        ))),
    }
}

/// Uploads the file the way the SDK sends its requests: once the server
/// rejects the access token as unknown, the token is refreshed and the file
/// sent once more, read from disk again.
async fn upload_file(
    client: &Client,
    source: &SourceFile,
    mime_type: &mime::Mime,
    encrypt: bool,
    report: &Arc<dyn Fn(u64) + Send + Sync>,
) -> Result<MediaSource, AttemptFailure> {
    let sent_token = client.access_token();
    let SentFile {
        response,
        mut encryption,
    } = send_file(
        client,
        source,
        mime_type,
        encrypt,
        sent_token.as_deref(),
        report,
    )
    .await;
    let response = response
        .map_err(|error| failed_attempt(&mut encryption, AttemptFailure::of_request(&error)))?;
    if response.status() != StatusCode::UNAUTHORIZED {
        return finished_upload(response, encryption).await;
    }
    refresh_rejected_token(client, response, sent_token.as_deref())
        .await
        .map_err(AttemptFailure::lasting)?;
    let access_token = client.access_token();
    let SentFile {
        response,
        mut encryption,
    } = send_file(
        client,
        source,
        mime_type,
        encrypt,
        access_token.as_deref(),
        report,
    )
    .await;
    let response = response
        .map_err(|error| failed_attempt(&mut encryption, AttemptFailure::of_request(&error)))?;
    if response.status() == StatusCode::UNAUTHORIZED {
        return Err(signed_out().into());
    }
    finished_upload(response, encryption).await
}

/// One attachment on its way past the send queue.
pub(in crate::client) struct StreamedJob {
    pub(in crate::client) room: Room,
    pub(in crate::client) transaction_id: OwnedTransactionId,
    pub(in crate::client) recipe: UploadRecipe,
    source: SourceFile,
    /// The file once the server has it, so that whatever fails after it does
    /// not send it all over again, unless the room's encryption changed.
    uploaded: Mutex<Option<MediaSource>>,
}

impl StreamedJob {
    pub(in crate::client) fn size(&self) -> u64 {
        self.source.size
    }

    fn uploaded(&self) -> std::sync::MutexGuard<'_, Option<MediaSource>> {
        self.uploaded
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Where a new attempt starts: behind the other uploads, unless the
    /// server already has the file.
    pub(in crate::client) fn resumed_step(&self) -> Step {
        let total = Some(self.source.size);
        if self.uploaded().is_some() {
            Step::Progress {
                phase: TransferPhase::Uploading,
                transferred: self.source.size,
                total,
            }
        } else {
            Step::Progress {
                phase: TransferPhase::Preparing,
                transferred: 0,
                total,
            }
        }
    }

    /// Whether anything sent now must be encrypted. An upload can wait for a
    /// long time, and the room may meanwhile turn encrypted, which the
    /// client's own state only learns from a sync that may lag behind or not
    /// run at all. So unless that state says encrypted, which is for good,
    /// the server decides, or a file would reach it in the clear.
    async fn room_is_encrypted(&self) -> Result<bool, AttemptFailure> {
        let known = self
            .room
            .latest_encryption_state()
            .await
            .map_err(|error| AttemptFailure::of_encryption_query(&error))?;
        if known.is_encrypted() {
            return Ok(true);
        }
        let request = get_state_event_for_key::v3::Request::new(
            self.room.room_id().to_owned(),
            StateEventType::RoomEncryption,
            String::new(),
        );
        let answer = self
            .room
            .client()
            .send(request)
            .with_request_config(RequestConfig::short_retry())
            .await;
        match answer {
            Ok(_) => Ok(true),
            Err(error) if error.client_api_error_kind() == Some(&ErrorKind::NotFound) => Ok(false),
            Err(error) => Err(AttemptFailure::of_encryption_query(&error)),
        }
    }

    /// The send queue encrypts by what the client knows, and would send the
    /// keys of an encrypted file in the clear if the server told this upload
    /// more than the sync told the client. Nothing but a sync can settle
    /// that, so this waits for one, and a cancel ends the wait.
    async fn wait_until_client_knows_of_encryption(&self) -> Result<(), AttemptFailure> {
        let mut updates = self.room.subscribe_info();
        while !self.room.encryption_state().is_encrypted() {
            if updates.next().await.is_none() {
                return Err(AttemptFailure::lasting(TransferError::new(
                    TransferFailure::Unknown,
                    "Upload failed: the room is gone",
                )));
            }
        }
        Ok(())
    }

    /// Waits for its turn among the session's uploads, which is what the
    /// transfer's preparing phase stands for here, and sends the file the
    /// way the room asks for by then.
    async fn upload_source(&self, id: &str, attempt: u32) -> Result<MediaSource, AttemptFailure> {
        let client = self.room.client();
        let size = self.source.size;
        let slots = UPLOAD_SLOTS.current();
        let _slot = slots.acquire().await.map_err(|error| {
            AttemptFailure::lasting(TransferError::from_error("Upload failed", &error))
        })?;
        let is_encrypted = self.room_is_encrypted().await?;
        transfers::update(
            id,
            Some(attempt),
            Step::Progress {
                phase: TransferPhase::Uploading,
                transferred: 0,
                total: Some(size),
            },
        );
        let reporter_id = id.to_owned();
        let report: Arc<dyn Fn(u64) + Send + Sync> = Arc::new(move |sent| {
            transfers::update(
                &reporter_id,
                Some(attempt),
                Step::Progress {
                    phase: TransferPhase::Uploading,
                    transferred: sent,
                    total: Some(size),
                },
            );
        });
        upload_file(
            &client,
            &self.source,
            self.recipe.mime_type(),
            is_encrypted,
            &report,
        )
        .await
    }

    /// Everything but the file itself goes through the usual small uploads.
    async fn upload(
        &self,
        id: &str,
        attempt: u32,
    ) -> Result<Raw<AnyMessageLikeEventContent>, AttemptFailure> {
        let (media, is_encrypted) = loop {
            let uploaded = self.uploaded().clone();
            let Some(media) = uploaded else {
                let media = self.upload_source(id, attempt).await?;
                *self.uploaded() = Some(media);
                continue;
            };
            let is_encrypted = self.room_is_encrypted().await?;
            if matches!(media, MediaSource::Encrypted(_)) == is_encrypted {
                break (media, is_encrypted);
            }
            *self.uploaded() = None;
            transfers::update(id, Some(attempt), self.resumed_step());
        };
        let thumbnail = upload_streamed_thumbnail(&self.room.client(), is_encrypted, &self.recipe)
            .await
            .map_err(|failure| AttemptFailure {
                is_recoverable: failure.is_transient,
                error: failure.error.into(),
            })?;
        if is_encrypted {
            self.wait_until_client_knows_of_encryption().await?;
        }
        streamed_message_content(&self.recipe, media, thumbnail)
            .map_err(|error| AttemptFailure::lasting(error.into()))
    }
}

/// Starts uploading `recipe`'s file, whose size the caller has checked, and
/// returns the id of the transfer that reports on it.
pub(in crate::client) async fn start_streamed_upload(
    room: &Room,
    recipe: UploadRecipe,
    path: &Path,
    size: u64,
) -> HubResult<String> {
    let source = SourceFile::inspect(path, size).map_err(|error| {
        HubError::sdk(&format!("Could not access {}", recipe.file_name()), &error)
    })?;
    // Only to refuse the file right away; each upload asks again when it runs.
    room.latest_encryption_state()
        .await
        .map_err(|error| HubError::sdk("Could not read the room encryption state", &error))?;
    let transaction_id = TransactionId::new();
    let job = Arc::new(StreamedJob {
        room: room.clone(),
        transaction_id: transaction_id.clone(),
        recipe,
        source,
        uploaded: Mutex::new(None),
    });
    show_pending_echo(&job);
    let id = transfers::track_streamed_upload(job)?;
    Ok(id)
}

/// Runs attempt `attempt` until the message is queued, the user has to step
/// in, or the task is aborted. Recoverable failures back off as a paused send
/// queue does, and for as long.
pub(in crate::client) async fn run_streamed_upload(
    id: String,
    attempt: u32,
    job: Arc<StreamedJob>,
) {
    let mut failures = 0;
    loop {
        match job.upload(&id, attempt).await {
            Ok(content) => {
                finish(&id, attempt, &job, content).await;
                return;
            }
            Err(AttemptFailure {
                error,
                is_recoverable,
            }) => {
                let step = Step::Fail {
                    error,
                    retries_automatically: is_recoverable,
                };
                transfers::update(&id, Some(attempt), step);
                set_pending_echo_state(
                    &job.transaction_id,
                    if is_recoverable {
                        ChatMessageSendState::Waiting
                    } else {
                        ChatMessageSendState::Failed
                    },
                );
                if !is_recoverable {
                    return;
                }
            }
        }
        tokio::time::sleep(resume_delay(failures)).await;
        failures = failures.saturating_add(1);
        set_pending_echo_state(&job.transaction_id, ChatMessageSendState::Sending);
        transfers::update(&id, Some(attempt), job.resumed_step());
    }
}

/// From here on the upload can no longer be cancelled, which keeps a cancel
/// from racing the message into the send queue.
async fn finish(
    id: &str,
    attempt: u32,
    job: &StreamedJob,
    content: Raw<AnyMessageLikeEventContent>,
) {
    if !transfers::claim_streamed_upload(id, attempt) {
        return;
    }
    match job
        .room
        .send_queue()
        .send_raw(content, "m.room.message".to_owned())
        .await
    {
        Ok(_) => {
            transfers::update(id, Some(attempt), Step::Complete);
            remove_pending_echo(&job.transaction_id);
        }
        Err(error) => {
            transfers::release_streamed_upload(id);
            transfers::update(
                id,
                Some(attempt),
                Step::Fail {
                    error: TransferError::from_error("Could not queue the message", &error),
                    retries_automatically: false,
                },
            );
            set_pending_echo_state(&job.transaction_id, ChatMessageSendState::Failed);
        }
    }
}

/// What a timeline shows for an upload until its message reaches the send
/// queue, in place of the local echo the SDK only makes from there on.
#[derive(Clone, PartialEq)]
pub(in crate::client) struct PendingEcho {
    room_id: OwnedRoomId,
    thread_root: Option<String>,
    transaction_id: OwnedTransactionId,
    message: ChatMessageData,
}

static PENDING_ECHOES: SessionLocal<watch::Sender<Vec<PendingEcho>>> =
    SessionLocal::new(|| watch::Sender::new(Vec::new()));

pub(in crate::client) fn subscribe_to_pending_echoes() -> watch::Receiver<Vec<PendingEcho>> {
    PENDING_ECHOES.current().subscribe()
}

/// The messages of `echoes` that belong in the given live timeline.
pub(in crate::client) fn pending_messages(
    echoes: &[PendingEcho],
    room_id: &RoomId,
    thread_root: Option<&str>,
) -> Vec<ChatMessageData> {
    echoes
        .iter()
        .filter(|echo| echo.room_id == room_id && echo.thread_root.as_deref() == thread_root)
        .map(|echo| echo.message.clone())
        .collect()
}

pub(in crate::client) fn show_pending_echo(job: &StreamedJob) {
    let echo = PendingEcho {
        room_id: job.room.room_id().to_owned(),
        thread_root: job.recipe.thread_root().map(ToString::to_string),
        transaction_id: job.transaction_id.clone(),
        message: pending_message(job),
    };
    PENDING_ECHOES
        .current()
        .send_modify(|echoes| echoes.push(echo));
}

pub(in crate::client) fn set_pending_echo_state(
    transaction_id: &TransactionId,
    state: ChatMessageSendState,
) {
    PENDING_ECHOES.current().send_if_modified(|echoes| {
        let echo = echoes
            .iter_mut()
            .find(|echo| echo.transaction_id == transaction_id);
        match echo {
            Some(echo) if echo.message.send_state != Some(state) => {
                echo.message.send_state = Some(state);
                true
            }
            _ => false,
        }
    });
}

pub(in crate::client) fn remove_pending_echo(transaction_id: &TransactionId) {
    PENDING_ECHOES.current().send_if_modified(|echoes| {
        let before = echoes.len();
        echoes.retain(|echo| echo.transaction_id != transaction_id);
        echoes.len() != before
    });
}

fn pending_message(job: &StreamedJob) -> ChatMessageData {
    let recipe = &job.recipe;
    let own_user_id = job.room.own_user_id().to_string();
    let file_name = recipe.file_name().to_owned();
    let video = recipe.video_info().map(|info| ChatVideoData {
        thumbnail_source: None,
        blurhash: info.blurhash.clone(),
        duration_millis: info
            .duration
            .and_then(|duration| u32::try_from(duration.as_millis()).ok()),
        width: info.width.and_then(|width| u32::try_from(width).ok()),
        height: info.height.and_then(|height| u32::try_from(height).ok()),
        loops: false,
    });
    let content_kind = if video.is_some() {
        MessageContentKind::Video
    } else {
        MessageContentKind::File
    };
    ChatMessageData {
        id: format!("pending-upload-{}", job.transaction_id),
        is_me: true,
        can_pin: false,
        file_name: Some(file_name.clone()),
        file_mime_type: Some(recipe.mime_type().essence_str().to_owned()),
        file_size: Some(job.source.size),
        video,
        timestamp_millis: i64::from(MilliSecondsSinceUnixEpoch::now().get()),
        reply_to_event_id: recipe.in_reply_to().map(ToString::to_string),
        send_state: Some(ChatMessageSendState::Sending),
        transaction_id: Some(job.transaction_id.to_string()),
        content_kind: Some(content_kind),
        ..plain_chat_message(
            None,
            own_user_id.clone(),
            own_user_id,
            recipe.caption().unwrap_or_default().to_owned(),
        )
    }
}

#[cfg(test)]
#[path = "streamed_upload_tests.rs"]
mod tests;
