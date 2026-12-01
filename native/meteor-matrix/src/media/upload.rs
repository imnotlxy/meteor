//! Getting an attachment's bytes to the media repository: read from disk a
//! chunk at a time and encrypted on the way, whatever the file weighs. This is
//! what the send queue runs for a row of [`SendKind::Upload`], and its row
//! decides how often: every attempt reads the file again.
//!
//! [`SendKind::Upload`]: meteor_store::SendKind::Upload

use super::{
    Media,
    fetch::NO_TIMEOUT,
    images::ImageRequest,
    outbox::{Recipe, SourceFile, folder_of_upload_row, upload_of_row},
    outgoing::file_changed,
    transfers::{Control, Step, TransferError, TransferMachine, UploadControl, upload_id},
    video_metadata::{Blank, apply_blanks},
};
use crate::error::OpError;
use crate::rooms::is_known_encrypted;
use crate::send::{MediaUploader, SendFailure, UploadError, unsent_attachment};
use bytes::Bytes;
use futures_util::{
    future::{AbortHandle, Abortable, BoxFuture},
    stream,
};
use http::header::{CONTENT_LENGTH, CONTENT_TYPE};
use matrix_sdk_crypto::{AttachmentEncryptor, MediaEncryptionInfo};
use meteor_dto::{ErrorCode, TransferFailure, TransferPhase};
use meteor_net::{NetError, Retry, SendOptions};
use meteor_store::{SendKind, SendRow, SendStage};
use reqwest::{Body, Url};
use ruma::{
    OwnedMxcUri, OwnedTransactionId, RoomId, TransactionId,
    api::{client::state::get_state_event_for_key, error::ErrorKind},
    events::{
        StateEventType,
        room::{EncryptedFile, MediaSource},
    },
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fmt,
    fs::File,
    io::{self, Read},
    path::PathBuf,
    sync::{Arc, Mutex, PoisonError},
    task::Poll,
};
use tokio::sync::{mpsc, oneshot};

const CHUNK_SIZE: usize = 256 * 1024;
/// What the connection gets at a time. It takes more whenever its buffers
/// have room, and what it has taken counts as sent, so the pieces are small:
/// the less it holds, the closer that count is to what has left.
const PIECE_SIZE: usize = 16 * 1024;
/// Bounds what an upload holds in memory, whatever the file's size: one
/// megabyte keeps the network fed while the disk catches up.
const CHUNKS_IN_FLIGHT: usize = 4;
/// Every running large upload ties up a thread of the blocking pool, a
/// connection and its chunks, and all of them share one uplink, so more at once
/// would finish none of them sooner. Two keep that uplink busy while one of
/// them waits for the server to answer.
pub(super) const MAX_CONCURRENT_LARGE_UPLOADS: usize = 2;

/// The file differs from the one the user sent, or is gone.
#[derive(Debug)]
struct SourceChanged;

impl fmt::Display for SourceChanged {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("the file changed before it was sent")
    }
}

impl std::error::Error for SourceChanged {}

fn changed() -> io::Error {
    io::Error::other(SourceChanged)
}

/// Reads exactly the file the user sent, failing with [`SourceChanged`] on
/// anything else, so a file cut short or grown is never sent as if complete.
/// What `blanks` say comes out replaced.
struct ExactFile<'a> {
    file: File,
    source: Option<&'a SourceFile>,
    blanks: &'a [Blank],
    size: u64,
    remaining: u64,
}

impl ExactFile<'_> {
    fn check_end(&mut self) -> io::Result<()> {
        let mut probe = [0u8; 1];
        let unchanged = match self.source {
            Some(source) => source.is_unchanged(&self.file, self.size)?,
            None => true,
        };
        if self.file.read(&mut probe)? != 0 || !unchanged {
            return Err(changed());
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
            return Err(changed());
        }
        apply_blanks(self.blanks, self.size - self.remaining, &mut buffer[..read]);
        self.remaining -= read as u64;
        Ok(read)
    }
}

#[derive(Debug)]
enum ReadFailure {
    /// Whoever consumed the chunks went away, which they report themselves.
    Stopped,
    Failed(io::Error),
}

/// A chunk on its way to the connection, a piece at a time.
#[derive(Default)]
pub(super) struct Pieces {
    pub(super) rest: Bytes,
    /// The bytes of all the pieces so far.
    pub(super) handed_on: u64,
}

impl Pieces {
    pub(super) fn next(&mut self) -> Bytes {
        let piece = self.rest.split_to(self.rest.len().min(PIECE_SIZE));
        self.handed_on += piece.len() as u64;
        piece
    }
}

type ChunkSender = mpsc::Sender<io::Result<Vec<u8>>>;
type ReadOutcome = Result<Option<MediaEncryptionInfo>, ReadFailure>;

fn send_chunks(reader: &mut impl Read, chunks: &ChunkSender) -> Result<(), ReadFailure> {
    loop {
        let mut chunk = vec![0; CHUNK_SIZE];
        let read = reader.read(&mut chunk).map_err(ReadFailure::Failed)?;
        if read == 0 {
            return Ok(());
        }
        chunk.truncate(read);
        chunks
            .blocking_send(Ok(chunk))
            .map_err(|_| ReadFailure::Stopped)?;
    }
}

/// What one upload reads.
#[derive(Clone)]
struct UploadBody {
    path: PathBuf,
    size: u64,
    /// `None` for a file of the outbox, which nobody else touches.
    source: Option<SourceFile>,
    blanks: Vec<Blank>,
    mime_type: String,
}

/// Reads the file into `chunks` for one attempt, encrypting it if asked to,
/// and hands `outcome` what came of it. A failed read ends the body with an
/// error only after `outcome` holds why, so the request it fails finds that.
fn read_attempt(
    body: &UploadBody,
    encrypt: bool,
    chunks: &ChunkSender,
    outcome: oneshot::Sender<ReadOutcome>,
) {
    let read = read_file(body, encrypt, chunks);
    let failed = matches!(read, Err(ReadFailure::Failed(_)));
    let _ = outcome.send(read);
    if failed {
        let _ = chunks.blocking_send(Err(io::Error::other("the file cannot be read")));
    }
}

/// Blocks whenever the network falls behind, and stops once `chunks` is
/// closed.
fn read_file(body: &UploadBody, encrypt: bool, chunks: &ChunkSender) -> ReadOutcome {
    let opened = File::open(&body.path).map_err(|error| match error.kind() {
        io::ErrorKind::NotFound => changed(),
        _ => error,
    });
    let file = match opened {
        Ok(file) => file,
        Err(error) => return Err(ReadFailure::Failed(error)),
    };
    let unchanged = match &body.source {
        Some(source) => source.is_unchanged(&file, body.size),
        None => Ok(true),
    };
    if !unchanged.map_err(ReadFailure::Failed)? {
        return Err(ReadFailure::Failed(changed()));
    }
    let mut reader = ExactFile {
        file,
        source: body.source.as_ref(),
        blanks: &body.blanks,
        size: body.size,
        remaining: body.size,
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

/// What failing to read the file means for the row.
fn read_failure(error: &io::Error) -> UploadError {
    let is_changed = error
        .get_ref()
        .is_some_and(|inner| inner.downcast_ref::<SourceChanged>().is_some());
    eprintln!("meteor: reading an attachment failed: {error}");
    UploadError::Failed(if is_changed {
        SendFailure::FileChanged
    } else {
        SendFailure::Refused
    })
}

/// The attempt the server answers, of the attempts one upload may take.
type LastRead = Arc<Mutex<Option<oneshot::Receiver<ReadOutcome>>>>;

fn take_last_read(last_read: &LastRead) -> Option<oneshot::Receiver<ReadOutcome>> {
    last_read
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .take()
}

#[derive(Deserialize)]
struct UploadResponse {
    content_uri: OwnedMxcUri,
}

fn transfer_error(error: &UploadError) -> (TransferError, bool) {
    match error {
        UploadError::Net(error) => (
            TransferError::from_net("Upload failed", error),
            error.is_transient(),
        ),
        UploadError::Failed(failure) => (upload_failure(failure), false),
    }
}

fn upload_failure(failure: &SendFailure) -> TransferError {
    let code = match failure {
        SendFailure::FileChanged => TransferFailure::FileChanged,
        SendFailure::TooLarge => TransferFailure::TooLarge,
        SendFailure::Forbidden | SendFailure::NotJoined => TransferFailure::Forbidden,
        SendFailure::Encryption
        | SendFailure::Refused
        | SendFailure::VerifiedIdentityChanged(_) => TransferFailure::Unknown,
    };
    TransferError::new(code, "Upload failed")
}

fn message_failure() -> TransferError {
    TransferError::new(TransferFailure::Unknown, "Could not send the message")
}

/// The fields of an event that point at `source`, `file` being what the
/// event's own key for an encrypted one is, and `url` for a plain one.
fn source_fields(
    fields: &mut serde_json::Map<String, Value>,
    url: &str,
    file: &str,
    source: &MediaSource,
) {
    match source {
        MediaSource::Plain(uri) => {
            fields.insert(url.to_owned(), json!(uri));
        }
        MediaSource::Encrypted(encrypted) => {
            fields.insert(url.to_owned(), Value::Null);
            fields.insert(file.to_owned(), json!(encrypted));
        }
    }
}

impl Media {
    fn upload_endpoint(&self) -> Result<Url, UploadError> {
        let mut url = self.inner.net.homeserver().clone();
        url.path_segments_mut()
            .map_err(|()| UploadError::Failed(SendFailure::Refused))?
            .pop_if_empty()
            .extend(["_matrix", "media", "v3", "upload"]);
        Ok(url)
    }

    /// Whether what is sent now must be encrypted. An upload can wait for a
    /// long time, and the room may meanwhile turn encrypted, which the store
    /// only learns from a sync that may lag behind or not run at all. So
    /// unless the store says encrypted, which is for good, the server decides,
    /// or a file would reach it in the clear.
    async fn room_is_encrypted(&self, room_id: &RoomId) -> Result<bool, UploadError> {
        let read_room = room_id.to_owned();
        let known = self
            .inner
            .store
            .read(move |tx| is_known_encrypted(tx, &read_room))
            .await
            .map_err(|error| {
                eprintln!("meteor: reading a room for its upload failed: {error}");
                UploadError::Failed(SendFailure::Refused)
            })?;
        if known {
            return Ok(true);
        }
        let request = get_state_event_for_key::v3::Request::new(
            room_id.to_owned(),
            StateEventType::RoomEncryption,
            String::new(),
        );
        let answer = self
            .inner
            .net
            .send_with(request, SendOptions::until_cancelled())
            .await;
        match answer {
            Ok(_) => Ok(true),
            Err(error) if error.api_kind() == Some(&ErrorKind::NotFound) => Ok(false),
            Err(error) => Err(error.into()),
        }
    }

    /// Sends the file once to the server, or as often as the server asks to
    /// wait. `report` hears what has left, in bytes of the file: encryption
    /// keeps its length.
    async fn send_body(
        &self,
        body: UploadBody,
        encrypt: bool,
        report: Arc<dyn Fn(u64) + Send + Sync>,
    ) -> Result<MediaSource, UploadError> {
        let url = self.upload_endpoint()?;
        let last_read = LastRead::default();
        let content_type = if encrypt {
            mime::APPLICATION_OCTET_STREAM.essence_str().to_owned()
        } else {
            body.mime_type.clone()
        };
        let answer = self
            .inner
            .net
            .send_streamed(Retry::UntilCancelled, |client, token| {
                let (chunks, mut received) = mpsc::channel(CHUNKS_IN_FLIGHT);
                let (outcome, read) = oneshot::channel();
                *last_read.lock().unwrap_or_else(PoisonError::into_inner) = Some(read);
                let read_body = body.clone();
                tokio::task::spawn_blocking(move || {
                    read_attempt(&read_body, encrypt, &chunks, outcome);
                });
                let report = report.clone();
                report(0);
                let mut pieces = Pieces::default();
                let stream = stream::poll_fn(move |context| {
                    if pieces.rest.is_empty() {
                        match received.poll_recv(context) {
                            Poll::Ready(Some(Ok(chunk))) => pieces.rest = Bytes::from(chunk),
                            Poll::Ready(Some(Err(error))) => return Poll::Ready(Some(Err(error))),
                            Poll::Ready(None) => return Poll::Ready(None),
                            Poll::Pending => return Poll::Pending,
                        }
                    }
                    let piece = pieces.next();
                    report(pieces.handed_on);
                    Poll::Ready(Some(Ok(piece)))
                });
                let request = client
                    .post(url.clone())
                    .timeout(NO_TIMEOUT)
                    .header(CONTENT_TYPE, &content_type)
                    // Without it the body would go out chunked, which not
                    // every proxy in front of a homeserver accepts for uploads.
                    .header(CONTENT_LENGTH, body.size)
                    .body(Body::wrap_stream(stream));
                match token {
                    Some(token) => request.bearer_auth(token),
                    None => request,
                }
            })
            .await;
        let read = take_last_read(&last_read);
        let response = match answer {
            Ok(response) => response,
            // A read that failed told why before it failed the body, so an
            // outcome missing here means the request failed on its own.
            Err(error) => {
                return Err(match read.map(|mut read| read.try_recv()) {
                    Some(Ok(Err(ReadFailure::Failed(failure)))) => read_failure(&failure),
                    _ => error.into(),
                });
            }
        };
        let answer = response.bytes().await.map_err(NetError::from)?;
        let uri = serde_json::from_slice::<UploadResponse>(&answer)
            .map_err(|_| UploadError::Failed(SendFailure::Refused))?
            .content_uri;
        // The server answers after the last byte, so the reader is done.
        let read = match read {
            Some(read) => read.await,
            None => return Err(UploadError::Failed(SendFailure::Refused)),
        };
        match read {
            Ok(Ok(Some(keys))) => Ok(MediaSource::Encrypted(Box::new(EncryptedFile::new(
                uri,
                keys.encryption_info,
                keys.hashes,
            )))),
            Ok(Ok(None)) => Ok(MediaSource::Plain(uri)),
            Ok(Err(ReadFailure::Failed(failure))) => Err(read_failure(&failure)),
            Ok(Err(ReadFailure::Stopped)) | Err(_) => {
                Err(UploadError::Failed(SendFailure::Refused))
            }
        }
    }

    fn report_upload(&self, id: &str, phase: TransferPhase, transferred: u64, total: u64) {
        let step = Step::Progress {
            phase,
            transferred,
            total: Some(total),
        };
        self.inner.transfers.update(id, None, step);
    }

    /// The thumbnail goes first: it is small, and failing after the file went
    /// would send all of the file again.
    async fn upload_sources(
        &self,
        recipe: &Recipe,
        transfer: &str,
        encrypt: bool,
    ) -> Result<(MediaSource, Option<MediaSource>), UploadError> {
        let outbox = &self.inner.outbox;
        let unreadable = |error: io::Error| read_failure(&error);
        let thumbnail = match &recipe.thumbnail {
            Some(thumbnail) => {
                let body = UploadBody {
                    path: outbox.thumbnail_path(&recipe.id).map_err(unreadable)?,
                    size: thumbnail.size,
                    source: None,
                    blanks: Vec::new(),
                    mime_type: thumbnail.mime_type.clone(),
                };
                Some(self.send_body(body, encrypt, Arc::new(|_| {})).await?)
            }
            None => None,
        };
        let body = UploadBody {
            path: outbox.file_path(recipe).map_err(unreadable)?,
            size: recipe.size,
            source: recipe.source.clone(),
            blanks: recipe.blanks.clone(),
            mime_type: recipe.mime_type.clone(),
        };
        let size = recipe.size;
        let (media, id) = (self.clone(), transfer.to_owned());
        let report = Arc::new(move |sent| {
            media.report_upload(&id, TransferPhase::Uploading, sent, size);
        });
        let file = self.send_body(body, encrypt, report).await?;
        Ok((file, thumbnail))
    }

    /// What the message of `recipe` gets once the server has its media. By
    /// then the room may have turned encrypted, and what went out in the clear
    /// has no place in it.
    async fn upload_fields(&self, recipe: &Recipe, transfer: &str) -> Result<Value, UploadError> {
        let slot = match recipe.is_large() {
            true => self.inner.large_upload_slots.acquire().await.ok(),
            false => None,
        };
        let (file, thumbnail) = loop {
            let encrypt = self.room_is_encrypted(&recipe.room_id).await?;
            let sources = self.upload_sources(recipe, transfer, encrypt).await?;
            if self.room_is_encrypted(&recipe.room_id).await? == encrypt {
                break sources;
            }
            self.report_upload(transfer, TransferPhase::Preparing, 0, recipe.size);
        };
        drop(slot);
        self.keep_images_of(recipe, &file, thumbnail.as_ref()).await;
        let mut fields = serde_json::Map::new();
        source_fields(&mut fields, "url", "file", &file);
        if let Some(thumbnail) = &thumbnail {
            let mut info = serde_json::Map::new();
            source_fields(&mut info, "thumbnail_url", "thumbnail_file", thumbnail);
            fields.insert("info".to_owned(), info.into());
        }
        Ok(fields.into())
    }

    /// What a sender just saw shouldn't have to come back from the server.
    async fn keep_images_of(
        &self,
        recipe: &Recipe,
        file: &MediaSource,
        thumbnail: Option<&MediaSource>,
    ) {
        let mut kept: Vec<(PathBuf, ImageRequest)> = Vec::new();
        if recipe.mime_type.starts_with("image/")
            && let Ok(path) = self.inner.outbox.file_path(recipe)
        {
            kept.push((path, ImageRequest::file(file.clone())));
        }
        if let Some(thumbnail) = thumbnail
            && let Ok(path) = self.inner.outbox.thumbnail_path(&recipe.id)
        {
            kept.push((path, ImageRequest::file(thumbnail.clone())));
        }
        let cache = self.inner.images.clone();
        let _ = self
            .inner
            .tasks
            .run_blocking(move || {
                for (path, request) in kept {
                    super::images::keep_image(&cache, &path, &request);
                }
            })
            .await;
    }

    /// The transfer of `recipe`, before its rows are in the queue.
    pub(crate) fn stage_upload(&self, recipe: &Recipe) {
        self.register_upload(recipe);
    }

    /// The rows of an upload made it into the queue.
    pub(crate) fn upload_queued(&self, message: &TransactionId) {
        self.inner.transfers.mark_in_queue(&upload_id(message));
    }

    /// The transfer of `recipe`, whose rows are in the queue. It is new after
    /// a restart, and starts over after a failure.
    fn track_upload(&self, recipe: &Recipe) -> String {
        let id = self.register_upload(recipe);
        self.inner.transfers.mark_in_queue(&id);
        self.inner
            .transfers
            .restart_failed(&id, TransferPhase::Preparing);
        id
    }

    fn register_upload(&self, recipe: &Recipe) -> String {
        let id = upload_id(&recipe.message_transaction);
        let transfers = &self.inner.transfers;
        if transfers.direction(&id).is_none() {
            transfers.insert(
                id.clone(),
                recipe.room_id.clone(),
                recipe.file_name.clone(),
                TransferMachine::new(TransferPhase::Preparing, Some(recipe.size)),
                Control::Upload(UploadControl {
                    transaction_id: recipe.message_transaction.clone(),
                    folder: recipe.id.clone(),
                    can_requeue: true,
                    in_queue: false,
                }),
            );
        }
        id
    }

    /// The transfers of what the queue holds, as nothing else would bring
    /// them back: a failed row only goes again when the user says so, and a
    /// message whose file the server has never gets to its upload.
    pub(super) fn restore_uploads(&self, rows: &[SendRow]) {
        let uploads = rows.iter().filter(|row| row.kind == SendKind::Upload);
        let uploading: HashSet<_> = uploads.filter_map(folder_of_upload_row).collect();
        for row in rows {
            let Some(folder) = unsent_attachment(row) else {
                continue;
            };
            let recipe = match self.inner.outbox.recipe(&folder) {
                Ok(recipe) => recipe,
                Err(error) => {
                    eprintln!("meteor: restoring an upload failed: {error}");
                    continue;
                }
            };
            let id = self.track_upload(&recipe);
            let uploaded = !uploading.contains(&folder);
            if row.stage == SendStage::Failed {
                let step = Step::Fail {
                    error: match uploaded {
                        true => message_failure(),
                        false => upload_failure(&SendFailure::of(row)),
                    },
                    retries_automatically: false,
                };
                self.inner.transfers.update(&id, None, step);
            } else if uploaded {
                self.report_upload(&id, TransferPhase::Sending, recipe.size, recipe.size);
            }
        }
    }

    async fn recipe(&self, id: &str) -> Result<Recipe, UploadError> {
        let media = self.clone();
        let id = id.to_owned();
        let read = self
            .inner
            .tasks
            .run_blocking(move || media.inner.outbox.recipe(&id))
            .await;
        match read {
            Some(Ok(recipe)) => Ok(recipe),
            Some(Err(error)) => Err(read_failure(&error)),
            None => Err(UploadError::Failed(SendFailure::Refused)),
        }
    }

    fn running_uploads(
        &self,
    ) -> std::sync::MutexGuard<'_, std::collections::HashMap<String, AbortHandle>> {
        self.inner
            .running_uploads
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    /// Ends the attempt under way, which reads no more of the file.
    pub(crate) fn stop_upload(&self, transfer: &str) {
        if let Some(handle) = self.running_uploads().remove(transfer) {
            handle.abort();
        }
    }

    /// The messages of the uploads that have not ended.
    pub(crate) fn running_upload_messages(&self) -> Vec<OwnedTransactionId> {
        self.inner.transfers.active_uploads()
    }

    async fn remove_folder_of(&self, transfer: &str) {
        let Some(folder) = self.inner.transfers.folder_of_upload(transfer) else {
            return;
        };
        let media = self.clone();
        let _ = self
            .inner
            .tasks
            .run_blocking(move || media.inner.outbox.remove(&folder))
            .await;
    }

    /// The message of an upload reached the room.
    pub(crate) async fn upload_sent(&self, message: &TransactionId) {
        let transfer = upload_id(message);
        self.remove_folder_of(&transfer).await;
        self.inner.transfers.update(&transfer, None, Step::Complete);
    }

    /// The rows of an upload left the queue while nobody read its reports,
    /// which may mean it was sent or taken back. A message only goes out after
    /// its upload, so how far the transfer got tells: before that it never
    /// left, and can go again.
    pub(crate) async fn upload_left_unseen(&self, message: &TransactionId) {
        match self.inner.transfers.phase(&upload_id(message)) {
            Some(TransferPhase::Sending) => self.upload_sent(message).await,
            Some(TransferPhase::Failed) => self.upload_taken_back(message, true),
            _ => self.upload_taken_back(message, false),
        }
    }

    /// The send queue took back the message of an upload, which ends what is
    /// under way, and may leave the user to start over. `may_have_been_sent`
    /// rules that out.
    pub(crate) fn upload_taken_back(&self, message: &TransactionId, may_have_been_sent: bool) {
        let transfer = upload_id(message);
        if self
            .inner
            .transfers
            .cancel_upload(&transfer, !may_have_been_sent)
        {
            self.stop_upload(&transfer);
        }
    }

    /// The message of an upload can't go. What failed in the upload itself
    /// reported that.
    pub(crate) fn upload_message_failed(&self, message: &TransactionId) {
        let transfer = upload_id(message);
        if self.inner.transfers.phase(&transfer) != Some(TransferPhase::Failed) {
            let step = Step::Fail {
                error: message_failure(),
                retries_automatically: false,
            };
            self.inner.transfers.update(&transfer, None, step);
        }
    }

    /// The message of an upload goes again. If its upload is yet to go, that
    /// reports so as it starts.
    pub(crate) fn upload_message_queued(&self, message: &TransactionId) {
        let transfer = upload_id(message);
        self.inner
            .transfers
            .restart_failed(&transfer, TransferPhase::Sending);
    }

    /// What it takes to send a cancelled upload all over again as a new
    /// message, which replaces the transfer.
    pub(crate) async fn requeued_recipe(
        &self,
        transfer: &str,
        message: OwnedTransactionId,
    ) -> Result<Recipe, OpError> {
        let gone = || OpError::not_found("The attachment is gone");
        let folder = self
            .inner
            .transfers
            .folder_of_upload(transfer)
            .ok_or_else(gone)?;
        let media = self.clone();
        let read = self
            .blocking(move || -> Result<Recipe, OpError> {
                let outbox = &media.inner.outbox;
                let mut recipe = outbox.recipe(&folder).map_err(|_| gone())?;
                if let Some(source) = &recipe.source {
                    let file = File::open(&source.path).map_err(|_| file_changed())?;
                    if !source
                        .is_unchanged(&file, recipe.size)
                        .map_err(|_| file_changed())?
                    {
                        return Err(file_changed());
                    }
                }
                recipe.message_transaction = message;
                outbox
                    .write_recipe(&recipe)
                    .map_err(|error| OpError::new(ErrorCode::Unknown, error.to_string()))?;
                Ok(recipe)
            })
            .await??;
        self.inner.transfers.replace(transfer);
        Ok(read)
    }

    /// A message that may have reached the room rules out any retry.
    pub(crate) fn can_retry_upload(&self, transfer: &str) -> bool {
        let data = self.inner.transfers.snapshot(transfer);
        data.is_some_and(|data| data.can_retry)
    }

    /// Whether the transfer can go again as a new message.
    pub(crate) fn can_requeue(&self, transfer: &str) -> bool {
        let data = self.inner.transfers.snapshot(transfer);
        data.is_some_and(|data| data.phase == TransferPhase::Cancelled && data.can_retry)
    }

    /// Drops what a failed attempt to queue `recipe` left behind.
    pub(crate) async fn forget_recipe(&self, recipe: &Recipe) {
        let (media, id) = (self.clone(), recipe.id.clone());
        let _ = self
            .inner
            .tasks
            .run_blocking(move || media.inner.outbox.remove(&id))
            .await;
    }

    async fn run_upload(&self, folder: &str) -> Result<Value, UploadError> {
        let recipe = self.recipe(folder).await?;
        let transfer = self.track_upload(&recipe);
        let (handle, registration) = AbortHandle::new_pair();
        self.running_uploads()
            .insert(transfer.clone(), handle.clone());
        // A cancel that came before the attempt had anything to stop.
        if self.inner.transfers.is_cancelled(&transfer) {
            handle.abort();
        }
        let attempt = Abortable::new(self.upload_fields(&recipe, &transfer), registration).await;
        self.running_uploads().remove(&transfer);
        // Nobody reads the row of an upload that was taken back.
        let fields = attempt.map_err(|_| UploadError::Failed(SendFailure::Refused))?;
        match &fields {
            Ok(_) => {
                self.report_upload(&transfer, TransferPhase::Sending, recipe.size, recipe.size)
            }
            Err(error) => {
                let (error, retries_automatically) = transfer_error(error);
                let step = Step::Fail {
                    error,
                    retries_automatically,
                };
                self.inner.transfers.update(&transfer, None, step);
            }
        }
        fields
    }
}

impl MediaUploader for Media {
    fn upload<'a>(
        &'a self,
        _room_id: &'a RoomId,
        request: &'a Value,
    ) -> BoxFuture<'a, Result<Value, UploadError>> {
        Box::pin(async move {
            match upload_of_row(request) {
                Some(folder) => self.run_upload(folder).await,
                None => Err(UploadError::Failed(SendFailure::Refused)),
            }
        })
    }
}

#[cfg(test)]
#[path = "upload_tests.rs"]
mod tests;
