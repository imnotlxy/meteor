//! Attachment uploads and downloads that keep running while the user moves
//! between rooms: their progress, cancellation and retry.
//!
//! Every transfer is a [`TransferMachine`] in one registry. Whatever reports
//! on a transfer (the send queue, a download task, a command) goes through
//! [`update`], which holds the registry lock while it applies the step and
//! emits the result. So a cancel and a completion that race are ordered, and
//! whichever comes second finds the transfer finished and is ignored.

use crate::client::session::registry;
use crate::client::session::registry::Session;
use crate::client::session::registry::{SessionGuard, SessionLocal};
use crate::client::{
    media::download::{self, DownloadRequest},
    media::streamed_upload::{
        StreamedJob, remove_pending_echo, run_streamed_upload, set_pending_echo_state,
    },
    messages::actions::{UploadRecipe, requeue_upload},
    messages::send_queue::resume_room_send_queue,
    session::lifecycle::{check_issuing_session, current_session},
};
use crate::dto::{
    ChatMessageSendState, TransferData, TransferDirection, TransferFailure, TransferPhase,
};
use crate::error::{ErrorCode, HubError, HubResult, categorize};
use crate::ffi::events;
use matrix_sdk::{
    Client, Room,
    ruma::{OwnedRoomId, OwnedTransactionId, TransactionId},
    send_queue::{RoomSendQueueUpdate, SendHandle, SendQueueUpdate},
    store::DependentQueuedRequestKind,
};
use std::{collections::HashMap, sync::Arc};
use tokio::{
    sync::broadcast::{
        self,
        error::{RecvError, TryRecvError},
    },
    task::AbortHandle,
    time::{Duration, Instant},
};

/// At most about ten progress events a second per transfer.
const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);
/// Finished transfers stay listed until dismissed, but not without bound.
const MAX_FINISHED_TRANSFERS: usize = 50;
/// What cancelled and failed uploads may hold in memory to be sent again:
/// enough for a batch of compressed photos, not for a day of giving up on
/// large ones.
const MAX_RETRY_COPIES_BYTES: u64 = 256 << 20;

/// Every code a transfer can fail with keeps its own failure, so the code
/// comes back unchanged through [`ErrorCode::from`]. A rejected password has
/// no place in a transfer and only ever means the server refused it, and
/// neither have a login of an account already signed in or of a server that
/// insists on refresh tokens, a folder name, a room address, what is learned
/// about a server before signing in to it, or an image refused before it
/// became a transfer.
impl From<ErrorCode> for TransferFailure {
    fn from(code: ErrorCode) -> Self {
        match code {
            ErrorCode::Network => Self::Network,
            ErrorCode::Timeout => Self::Timeout,
            ErrorCode::RateLimited => Self::RateLimited,
            ErrorCode::Forbidden | ErrorCode::IncorrectPassword => Self::Forbidden,
            ErrorCode::NotFound => Self::NotFound,
            ErrorCode::TooLarge => Self::TooLarge,
            ErrorCode::Server => Self::Server,
            ErrorCode::SessionEnded => Self::SignedOut,
            ErrorCode::Unsupported => Self::Unsupported,
            ErrorCode::Invalid
            | ErrorCode::UserDeactivated
            | ErrorCode::UserLocked
            | ErrorCode::LoginCancelled
            | ErrorCode::AccountExists
            | ErrorCode::RefreshTokensRequired
            | ErrorCode::NeedsSignIn
            | ErrorCode::WrongAccount
            | ErrorCode::FolderExists
            | ErrorCode::MetadataNotRemovable
            | ErrorCode::AddressInUse
            | ErrorCode::InvalidServerAddress
            | ErrorCode::ServerNotFound
            | ErrorCode::NotMatrixServer => Self::Invalid,
            ErrorCode::SyncKeepsFailing | ErrorCode::Unknown => Self::Unknown,
        }
    }
}

/// The failures that only happen around a transfer take the code that tells
/// the user most: an encrypted file that does not match its hashes is the
/// server's answer gone wrong, and a refused location is a refusal.
impl From<TransferFailure> for ErrorCode {
    fn from(failure: TransferFailure) -> Self {
        match failure {
            TransferFailure::Network => Self::Network,
            TransferFailure::Timeout => Self::Timeout,
            TransferFailure::RateLimited => Self::RateLimited,
            TransferFailure::Forbidden | TransferFailure::SaveDenied => Self::Forbidden,
            TransferFailure::SignedOut => Self::SessionEnded,
            TransferFailure::NotFound => Self::NotFound,
            TransferFailure::TooLarge => Self::TooLarge,
            TransferFailure::Server | TransferFailure::Decryption => Self::Server,
            TransferFailure::Unsupported => Self::Unsupported,
            TransferFailure::Invalid | TransferFailure::FileChanged => Self::Invalid,
            TransferFailure::StorageFull | TransferFailure::Unknown => Self::Unknown,
        }
    }
}

/// Why a transfer failed, for [`Step::Fail`].
#[derive(Clone, Debug, PartialEq)]
pub(in crate::client) struct TransferError {
    pub failure: TransferFailure,
    pub message: String,
}

impl TransferError {
    pub(in crate::client) fn new(failure: TransferFailure, message: impl Into<String>) -> Self {
        Self {
            failure,
            message: message.into(),
        }
    }

    pub(in crate::client) fn from_error<E: std::error::Error + 'static>(
        context: &str,
        error: &E,
    ) -> Self {
        Self::new(
            categorize(error).into(),
            format!("{context}: {}", crate::client::describe_error(error)),
        )
    }
}

impl From<HubError> for TransferError {
    fn from(error: HubError) -> Self {
        Self::new(error.code.into(), error.message)
    }
}

/// Something that happened to a transfer.
#[derive(Clone, Debug, PartialEq)]
pub(in crate::client) enum Step {
    Progress {
        phase: TransferPhase,
        transferred: u64,
        total: Option<u64>,
    },
    Complete,
    Fail {
        error: TransferError,
        retries_automatically: bool,
    },
    Cancel,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::client) enum Outcome {
    /// Stale, or the transfer had already finished.
    Ignored,
    /// Only the byte counts moved.
    Progressed,
    /// The phase changed.
    Changed,
}

/// The state of one transfer. Completed and cancelled are final; a failed
/// transfer can still recover, either because the send queue resumes it or
/// because the user retries.
#[derive(Clone, Debug, PartialEq)]
pub(in crate::client) struct TransferMachine {
    phase: TransferPhase,
    transferred: u64,
    total: Option<u64>,
    error: Option<TransferError>,
    retries_automatically: bool,
    /// Bumped on every retry, so a step from an earlier attempt's task,
    /// which may still be winding down, cannot touch the new attempt.
    attempt: u32,
}

impl TransferMachine {
    pub(in crate::client) fn new(phase: TransferPhase, total: Option<u64>) -> Self {
        Self {
            phase,
            transferred: 0,
            total,
            error: None,
            retries_automatically: false,
            attempt: 0,
        }
    }

    #[cfg(test)]
    fn phase(&self) -> TransferPhase {
        self.phase
    }

    #[cfg(test)]
    fn attempt(&self) -> u32 {
        self.attempt
    }

    /// `attempt` is `None` for reports that belong to whichever attempt is
    /// current, like send queue updates for the same local echo.
    pub(in crate::client) fn apply(&mut self, attempt: Option<u32>, step: Step) -> Outcome {
        if self.phase.is_final() || attempt.is_some_and(|attempt| attempt != self.attempt) {
            return Outcome::Ignored;
        }
        match step {
            Step::Progress {
                phase,
                transferred,
                total,
            } => {
                if !phase.is_active() {
                    return Outcome::Ignored;
                }
                let phase_changed = phase != self.phase;
                let moved = transferred != self.transferred || total != self.total;
                self.phase = phase;
                self.transferred = transferred;
                self.total = total;
                self.error = None;
                self.retries_automatically = false;
                if phase_changed {
                    Outcome::Changed
                } else if moved {
                    Outcome::Progressed
                } else {
                    Outcome::Ignored
                }
            }
            Step::Complete => {
                self.phase = TransferPhase::Completed;
                if let Some(total) = self.total {
                    self.transferred = total;
                }
                self.error = None;
                self.retries_automatically = false;
                Outcome::Changed
            }
            Step::Fail {
                error,
                retries_automatically,
            } => {
                self.phase = TransferPhase::Failed;
                self.error = Some(error);
                self.retries_automatically = retries_automatically;
                Outcome::Changed
            }
            Step::Cancel => {
                self.phase = TransferPhase::Cancelled;
                self.retries_automatically = false;
                Outcome::Changed
            }
        }
    }

    /// Starts the next attempt of a failed or cancelled transfer, returning
    /// its number, or `None` when there is nothing to retry.
    pub(in crate::client) fn restart(
        &mut self,
        phase: TransferPhase,
        total: Option<u64>,
    ) -> Option<u32> {
        if !matches!(self.phase, TransferPhase::Failed | TransferPhase::Cancelled) {
            return None;
        }
        self.attempt = self.attempt.wrapping_add(1);
        self.phase = phase;
        self.transferred = 0;
        self.total = total;
        self.error = None;
        self.retries_automatically = false;
        Some(self.attempt)
    }
}

/// Holds back progress that comes sooner than [`PROGRESS_INTERVAL`] after the
/// last event, until it is due.
#[derive(Clone, Copy, Debug, Default)]
struct Throttle {
    last_sent: Option<Instant>,
    pending: bool,
}

impl Throttle {
    /// Whether progress may be sent now; otherwise it waits for [`Self::due_at`].
    fn on_progress(&mut self, now: Instant) -> bool {
        if self
            .last_sent
            .is_some_and(|last_sent| now < last_sent + PROGRESS_INTERVAL)
        {
            self.pending = true;
            return false;
        }
        self.sent(now);
        true
    }

    fn sent(&mut self, now: Instant) {
        self.last_sent = Some(now);
        self.pending = false;
    }

    fn due_at(&self) -> Option<Instant> {
        if !self.pending {
            return None;
        }
        Some(
            self.last_sent
                .map_or_else(Instant::now, |last_sent| last_sent + PROGRESS_INTERVAL),
        )
    }
}

struct UploadControl {
    room: Room,
    handle: SendHandle,
    transaction_id: OwnedTransactionId,
    is_encrypted: bool,
    /// What it takes to send the attachment again once it was cancelled.
    recipe: Option<UploadRecipe>,
    watcher: Option<AbortHandle>,
}

/// An upload past the send queue, which this registry alone can stop.
struct StreamedControl {
    job: Arc<StreamedJob>,
    task: Option<AbortHandle>,
    /// Its message is going into the send queue, which is not taken back.
    handed_over: bool,
}

struct DownloadControl {
    /// Of the session the download belongs to, which outlives it.
    client: Arc<Client>,
    request: Arc<DownloadRequest>,
    task: Option<AbortHandle>,
}

enum Control {
    Upload(Box<UploadControl>),
    Streamed(StreamedControl),
    Download(DownloadControl),
}

struct Entry {
    /// Registration order, for pruning the oldest finished transfers.
    order: u64,
    session: u64,
    room_id: OwnedRoomId,
    file_name: String,
    machine: TransferMachine,
    throttle: Throttle,
    control: Control,
    #[cfg(test)]
    history: Vec<TransferData>,
}

impl Entry {
    fn retry_copy_size(&self) -> Option<u64> {
        let Control::Upload(upload) = &self.control else {
            return None;
        };
        upload.recipe.as_ref()?.memory_size()
    }

    fn drop_recipe(&mut self) {
        if let Control::Upload(upload) = &mut self.control {
            upload.recipe = None;
        }
    }

    fn data(&self, id: &str) -> TransferData {
        let phase = self.machine.phase;
        let (direction, transaction_id, media_source, can_retry) = match &self.control {
            Control::Upload(upload) => (
                TransferDirection::Upload,
                Some(upload.transaction_id.to_string()),
                None,
                phase == TransferPhase::Failed
                    || (phase == TransferPhase::Cancelled && upload.recipe.is_some()),
            ),
            Control::Streamed(streamed) => (
                TransferDirection::Upload,
                Some(streamed.job.transaction_id.to_string()),
                None,
                matches!(phase, TransferPhase::Failed | TransferPhase::Cancelled),
            ),
            Control::Download(download) => (
                TransferDirection::Download,
                None,
                Some(download.request.media_source.clone()),
                matches!(phase, TransferPhase::Failed | TransferPhase::Cancelled),
            ),
        };
        let is_upload = direction == TransferDirection::Upload;
        TransferData {
            id: id.to_owned(),
            direction,
            room_id: self.room_id.to_string(),
            transaction_id,
            media_source,
            file_name: self.file_name.clone(),
            phase,
            transferred_bytes: self.machine.transferred,
            total_bytes: self.machine.total,
            failure: self.machine.error.as_ref().map(|error| error.failure),
            error_message: self
                .machine
                .error
                .as_ref()
                .map(|error| error.message.clone()),
            retries_automatically: self.machine.retries_automatically,
            // A failed upload is still a local echo that can be dropped.
            can_cancel: phase.is_active() || (is_upload && phase == TransferPhase::Failed),
            can_retry,
        }
    }

    fn emit(&mut self, id: &str) {
        let data = self.data(id);
        events::transfer_updated(&registry::running(), &data);
        #[cfg(test)]
        self.history.push(data);
    }

    fn stop_tasks(&self) {
        match &self.control {
            Control::Upload(upload) => {
                if let Some(watcher) = &upload.watcher {
                    watcher.abort();
                }
            }
            Control::Streamed(streamed) => {
                if let Some(task) = &streamed.task {
                    task.abort();
                }
            }
            Control::Download(download) => {
                if let Some(task) = &download.task {
                    task.abort();
                }
            }
        }
    }
}

#[derive(Default)]
struct Registry {
    entries: HashMap<String, Entry>,
    next_order: u64,
    flusher_running: bool,
}

static REGISTRY: SessionLocal<parking_lot::Mutex<Registry>> =
    SessionLocal::new(parking_lot::Mutex::default);

fn transfer_registry() -> SessionGuard<Registry> {
    REGISTRY.current().lock_arc()
}

impl Registry {
    /// Fails when the command registering it was issued in a session that
    /// has since ended; checked under the lock that [`reset_for_new_session`]
    /// takes, so no transfer of an old session survives the reset.
    fn insert(
        &mut self,
        id: String,
        room_id: OwnedRoomId,
        file_name: String,
        machine: TransferMachine,
        control: Control,
    ) -> HubResult<()> {
        check_issuing_session()?;
        let order = self.next_order;
        self.next_order += 1;
        let mut entry = Entry {
            order,
            session: current_session(),
            room_id,
            file_name,
            machine,
            throttle: Throttle::default(),
            control,
            #[cfg(test)]
            history: Vec::new(),
        };
        entry.throttle.sent(Instant::now());
        entry.emit(&id);
        self.entries.insert(id, entry);
        self.prune_finished();
        Ok(())
    }

    fn prune_finished(&mut self) {
        let mut finished: Vec<(u64, String)> = self
            .entries
            .iter()
            .filter(|(_, entry)| entry.machine.phase.is_final())
            .map(|(id, entry)| (entry.order, id.clone()))
            .collect();
        if finished.len() <= MAX_FINISHED_TRANSFERS {
            return;
        }
        finished.sort_unstable();
        let excess = finished.len() - MAX_FINISHED_TRANSFERS;
        for (_, id) in finished.into_iter().take(excess) {
            self.remove(&id);
        }
    }

    /// Oldest first, an upload that loses its copy can no longer start over,
    /// and says so.
    fn trim_retry_copies(&mut self, budget: u64) {
        let mut held: Vec<(u64, String, u64)> = self
            .entries
            .iter()
            .filter(|(_, entry)| entry.machine.phase.is_final())
            .filter_map(|(id, entry)| Some((entry.order, id.clone(), entry.retry_copy_size()?)))
            .collect();
        let mut total: u64 = held.iter().map(|(_, _, size)| size).sum();
        held.sort_unstable();
        for (_, id, size) in held {
            if total <= budget {
                return;
            }
            total -= size;
            if let Some(entry) = self.entries.get_mut(&id) {
                entry.drop_recipe();
                entry.throttle.sent(Instant::now());
                entry.emit(&id);
            }
        }
    }

    fn remove(&mut self, id: &str) -> Option<Entry> {
        let entry = self.entries.remove(id)?;
        entry.stop_tasks();
        if let Control::Streamed(streamed) = &entry.control {
            remove_pending_echo(&streamed.job.transaction_id);
        }
        events::transfer_removed(&registry::running(), id);
        Some(entry)
    }

    fn ensure_flusher(&mut self) {
        if self.flusher_running {
            return;
        }
        let Ok(runtime) = tokio::runtime::Handle::try_current() else {
            return;
        };
        self.flusher_running = true;
        runtime.spawn(flush_pending_progress());
    }
}

/// Sends progress the throttle held back once it is due, then stops when
/// nothing is pending.
async fn flush_pending_progress() {
    loop {
        let next_due = {
            let mut registry = transfer_registry();
            let now = Instant::now();
            let mut next_due: Option<Instant> = None;
            for (id, entry) in registry.entries.iter_mut() {
                match entry.throttle.due_at() {
                    Some(due_at) if due_at <= now => {
                        entry.throttle.sent(now);
                        entry.emit(id);
                    }
                    Some(due_at) => {
                        next_due = Some(next_due.map_or(due_at, |next| next.min(due_at)));
                    }
                    None => {}
                }
            }
            if next_due.is_none() {
                registry.flusher_running = false;
            }
            next_due
        };
        match next_due {
            Some(due_at) => tokio::time::sleep_until(due_at).await,
            None => return,
        }
    }
}

/// Applies `step` to the transfer and tells Dart, returning what it did and
/// the transfer's phase afterwards, or `None` once the transfer is gone.
pub(in crate::client) fn update(
    id: &str,
    attempt: Option<u32>,
    step: Step,
) -> Option<(Outcome, TransferPhase)> {
    let mut registry = transfer_registry();
    let entry = registry.entries.get_mut(id)?;
    let outcome = entry.machine.apply(attempt, step);
    let phase = entry.machine.phase;
    if phase == TransferPhase::Completed {
        entry.drop_recipe();
    }
    let now = Instant::now();
    match outcome {
        Outcome::Changed => {
            entry.throttle.sent(now);
            entry.emit(id);
        }
        Outcome::Progressed => {
            if entry.throttle.on_progress(now) {
                entry.emit(id);
            } else {
                registry.ensure_flusher();
            }
        }
        Outcome::Ignored => {}
    }
    if phase.is_final() {
        registry.prune_finished();
        registry.trim_retry_copies(MAX_RETRY_COPIES_BYTES);
    }
    Some((outcome, phase))
}

/// Whether the upload still holds what it takes to queue it again.
#[cfg(test)]
pub(super) fn holds_recipe(id: &str) -> bool {
    matches!(
        transfer_registry().entries.get(id),
        Some(Entry { control: Control::Upload(upload), .. }) if upload.recipe.is_some()
    )
}

#[cfg(test)]
pub(super) fn trim_retry_copies_to(budget: u64) {
    transfer_registry().trim_retry_copies(budget);
}

/// Whether the task working on `attempt` should keep going.
pub(in crate::client) fn is_current_attempt(id: &str, attempt: u32) -> bool {
    transfer_registry()
        .entries
        .get(id)
        .is_some_and(|entry| entry.machine.attempt == attempt && !entry.machine.phase.is_final())
}

/// The transfers of the current session, for a Dart isolate that starts
/// over after a hot restart.
pub fn list_transfers() -> HubResult<Vec<TransferData>> {
    check_issuing_session()?;
    let session = current_session();
    let registry = transfer_registry();
    let mut entries: Vec<(&String, &Entry)> = registry
        .entries
        .iter()
        .filter(|(_, entry)| entry.session == session)
        .collect();
    entries.sort_unstable_by_key(|(_, entry)| entry.order);
    Ok(entries
        .into_iter()
        .map(|(id, entry)| entry.data(id))
        .collect())
}

/// Drops the transfers of the session that just ended, stopping their tasks;
/// a download task cleans up its partial files as it is dropped.
pub(in crate::client) fn reset_for_new_session(ended_session: &Session, session: u64) {
    let transfers = REGISTRY.of(ended_session);
    let mut registry = transfers.lock();
    let ended: Vec<String> = registry
        .entries
        .iter()
        .filter(|(_, entry)| entry.session != session)
        .map(|(id, _)| id.clone())
        .collect();
    for id in ended {
        registry.remove(&id);
    }
}

pub(in crate::client) fn upload_id(transaction_id: &OwnedTransactionId) -> String {
    format!("upload:{transaction_id}")
}

/// An attachment the send queue just accepted.
pub(in crate::client) struct QueuedUpload {
    pub handle: SendHandle,
    pub transaction_id: OwnedTransactionId,
    pub file_name: String,
    pub size: u64,
    pub is_encrypted: bool,
    pub recipe: Option<UploadRecipe>,
}

/// Starts following an attachment the send queue just accepted. `updates`
/// must have been subscribed before the attachment was queued, so that no
/// progress is missed.
pub(in crate::client) fn track_upload(
    room: &Room,
    upload: QueuedUpload,
    updates: UploadUpdates,
) -> HubResult<String> {
    let QueuedUpload {
        handle,
        transaction_id,
        file_name,
        size,
        is_encrypted,
        recipe,
    } = upload;
    let id = upload_id(&transaction_id);
    let mut registry = transfer_registry();
    registry.insert(
        id.clone(),
        room.room_id().to_owned(),
        file_name,
        TransferMachine::new(initial_upload_phase(is_encrypted), Some(size)),
        Control::Upload(Box::new(UploadControl {
            room: room.clone(),
            handle,
            transaction_id: transaction_id.clone(),
            is_encrypted,
            recipe,
            watcher: None,
        })),
    )?;
    let watcher = crate::client::session::registry::spawn(watch_upload(
        id.clone(),
        transaction_id,
        size,
        is_encrypted,
        updates,
    ));
    if let Some(Entry {
        control: Control::Upload(upload),
        ..
    }) = registry.entries.get_mut(&id)
    {
        upload.watcher = Some(watcher.abort_handle());
    }
    Ok(id)
}

/// Starts following and running an upload past the send queue.
pub(in crate::client) fn track_streamed_upload(job: Arc<StreamedJob>) -> HubResult<String> {
    let id = upload_id(&job.transaction_id);
    let mut registry = transfer_registry();
    registry.insert(
        id.clone(),
        job.room.room_id().to_owned(),
        job.recipe.file_name().to_owned(),
        TransferMachine::new(TransferPhase::Preparing, Some(job.size())),
        Control::Streamed(StreamedControl {
            job: job.clone(),
            task: None,
            handed_over: false,
        }),
    )?;
    start_streamed_attempt(&mut registry, &id, job, 0);
    Ok(id)
}

fn start_streamed_attempt(registry: &mut Registry, id: &str, job: Arc<StreamedJob>, attempt: u32) {
    let task =
        crate::client::session::registry::spawn(run_streamed_upload(id.to_owned(), attempt, job));
    if let Some(Entry {
        control: Control::Streamed(streamed),
        ..
    }) = registry.entries.get_mut(id)
    {
        streamed.task = Some(task.abort_handle());
    }
}

/// Marks the upload as handing its message to the send queue, unless attempt
/// `attempt` was cancelled or replaced first.
pub(in crate::client) fn claim_streamed_upload(id: &str, attempt: u32) -> bool {
    let mut registry = transfer_registry();
    let Some(entry) = registry.entries.get_mut(id) else {
        return false;
    };
    let Control::Streamed(streamed) = &mut entry.control else {
        return false;
    };
    let total = entry.machine.total;
    let step = Step::Progress {
        phase: TransferPhase::Sending,
        transferred: total.unwrap_or_default(),
        total,
    };
    if entry.machine.apply(Some(attempt), step) == Outcome::Ignored {
        return false;
    }
    streamed.handed_over = true;
    entry.throttle.sent(Instant::now());
    entry.emit(id);
    true
}

/// The send queue refused the message, so the upload can be stopped again.
pub(in crate::client) fn release_streamed_upload(id: &str) {
    if let Some(Entry {
        control: Control::Streamed(streamed),
        ..
    }) = transfer_registry().entries.get_mut(id)
    {
        streamed.handed_over = false;
    }
}

/// The transfer behind a pending echo, if `transaction_id` names one.
pub(in crate::client) fn streamed_upload_id(transaction_id: &TransactionId) -> Option<String> {
    let id = upload_id(&transaction_id.to_owned());
    matches!(
        transfer_registry().entries.get(&id),
        Some(Entry {
            control: Control::Streamed(_),
            ..
        })
    )
    .then_some(id)
}

/// The SDK reports nothing while it encrypts a file, which it does in one go
/// before the upload starts.
fn initial_upload_phase(is_encrypted: bool) -> TransferPhase {
    if is_encrypted {
        TransferPhase::Encrypting
    } else {
        TransferPhase::Preparing
    }
}

/// Send queue subscriptions for one upload: the room's own channel carries
/// the upload progress, the client-wide one the outcome. Progress arrives for
/// every few kilobytes and can overflow the room channel, but the client-wide
/// one is not flooded, so a send or a failure is not missed.
pub(in crate::client) struct UploadUpdates {
    pub room: broadcast::Receiver<RoomSendQueueUpdate>,
    pub client: broadcast::Receiver<SendQueueUpdate>,
}

impl UploadUpdates {
    pub(in crate::client) async fn subscribe(client: &Client, room: &Room) -> HubResult<Self> {
        let client_updates = client.send_queue().subscribe();
        let (_, room_updates) = room
            .send_queue()
            .subscribe()
            .await
            .map_err(|error| HubError::sdk("Could not follow the upload", &error))?;
        Ok(Self {
            room: room_updates,
            client: client_updates,
        })
    }
}

async fn watch_upload(
    id: String,
    transaction_id: OwnedTransactionId,
    size: u64,
    is_encrypted: bool,
    mut updates: UploadUpdates,
) {
    let Some(room_id) = transfer_registry()
        .entries
        .get(&id)
        .map(|entry| entry.room_id.clone())
    else {
        return;
    };
    loop {
        let step = tokio::select! {
            update = updates.room.recv() => match update {
                Ok(update) => upload_progress_step(&transaction_id, size, update),
                Err(RecvError::Lagged(_)) => None,
                Err(RecvError::Closed) => return,
            },
            update = updates.client.recv() => match update {
                Ok(SendQueueUpdate { room_id: update_room_id, update }) if update_room_id == room_id => {
                    upload_outcome_step(&transaction_id, is_encrypted, update)
                }
                Ok(_) => None,
                Err(RecvError::Lagged(_)) => None,
                Err(RecvError::Closed) => return,
            },
        };
        let Some(step) = step else {
            continue;
        };
        match update(&id, None, step) {
            Some((_, phase)) if !phase.is_final() => {}
            _ => return,
        }
    }
}

fn upload_progress_step(
    transaction_id: &OwnedTransactionId,
    size: u64,
    update: RoomSendQueueUpdate,
) -> Option<Step> {
    let RoomSendQueueUpdate::MediaUpload {
        related_to,
        file,
        progress,
        ..
    } = update
    else {
        return None;
    };
    if &related_to != transaction_id {
        return None;
    }
    // Progress counts bytes of the unencrypted file, like `size`.
    let total = (progress.total > 0).then_some(progress.total as u64);
    Some(if file.is_some() {
        Step::Progress {
            phase: TransferPhase::Sending,
            transferred: size,
            total: Some(size),
        }
    } else {
        Step::Progress {
            phase: TransferPhase::Uploading,
            transferred: progress.current as u64,
            total,
        }
    })
}

fn upload_outcome_step(
    transaction_id: &OwnedTransactionId,
    is_encrypted: bool,
    update: RoomSendQueueUpdate,
) -> Option<Step> {
    match update {
        RoomSendQueueUpdate::SentEvent {
            transaction_id: sent,
            ..
        } if &sent == transaction_id => Some(Step::Complete),
        RoomSendQueueUpdate::CancelledLocalEvent {
            transaction_id: cancelled,
        } if &cancelled == transaction_id => Some(Step::Cancel),
        RoomSendQueueUpdate::SendError {
            transaction_id: failed,
            error,
            is_recoverable,
        } if &failed == transaction_id => Some(Step::Fail {
            error: TransferError::from_error("Upload failed", &*error),
            retries_automatically: is_recoverable,
        }),
        RoomSendQueueUpdate::RetryEvent {
            transaction_id: retried,
        } if &retried == transaction_id => Some(Step::Progress {
            phase: initial_upload_phase(is_encrypted),
            transferred: 0,
            total: None,
        }),
        _ => None,
    }
}

/// Registers a download and starts its first attempt.
pub(in crate::client) fn track_download(
    id: String,
    client: Arc<Client>,
    room_id: OwnedRoomId,
    request: Arc<DownloadRequest>,
) -> HubResult<()> {
    let mut registry = transfer_registry();
    registry.insert(
        id.clone(),
        room_id,
        request.file_name.clone(),
        TransferMachine::new(TransferPhase::Preparing, None),
        Control::Download(DownloadControl {
            client: client.clone(),
            request: request.clone(),
            task: None,
        }),
    )?;
    start_download_attempt(&mut registry, &id, client, request, 0);
    Ok(())
}

fn start_download_attempt(
    registry: &mut Registry,
    id: &str,
    client: Arc<Client>,
    request: Arc<DownloadRequest>,
    attempt: u32,
) {
    let task = crate::client::session::registry::spawn(download::run(
        id.to_owned(),
        attempt,
        client,
        request,
    ));
    if let Some(Entry {
        control: Control::Download(download),
        ..
    }) = registry.entries.get_mut(id)
    {
        download.task = Some(task.abort_handle());
    }
}

/// Stops a transfer that has not finished. Returns `false` when it finished
/// first: an upload that already reached the server is not taken back.
pub async fn cancel_transfer(id: &str) -> HubResult<bool> {
    check_issuing_session()?;
    let upload = {
        let mut registry = transfer_registry();
        let Some(entry) = registry.entries.get_mut(id) else {
            return Ok(false);
        };
        if !entry.data(id).can_cancel {
            return Ok(false);
        }
        match &mut entry.control {
            Control::Download(download) => {
                if let Some(task) = &download.task {
                    task.abort();
                }
                entry.machine.apply(None, Step::Cancel);
                entry.throttle.sent(Instant::now());
                entry.emit(id);
                return Ok(true);
            }
            Control::Streamed(streamed) => {
                if streamed.handed_over {
                    return Ok(false);
                }
                if let Some(task) = &streamed.task {
                    task.abort();
                }
                let transaction_id = streamed.job.transaction_id.clone();
                entry.machine.apply(None, Step::Cancel);
                entry.throttle.sent(Instant::now());
                entry.emit(id);
                remove_pending_echo(&transaction_id);
                return Ok(true);
            }
            // Held back until it is clear the message was not sent, so the
            // cancelled upload cannot be retried before that.
            Control::Upload(upload) => (
                upload.handle.clone(),
                upload.room.clone(),
                upload.transaction_id.clone(),
                upload.recipe.take(),
            ),
        }
    };
    let (handle, room, transaction_id, recipe) = upload;
    let mut sent_updates = room.client().send_queue().subscribe();
    let aborted = match handle.abort().await {
        Ok(aborted) => aborted,
        Err(error) => {
            restore_recipe(id, recipe);
            return Err(HubError::sdk("Could not cancel the upload", &error));
        }
    };
    if !aborted {
        restore_recipe(id, recipe);
    } else {
        let sent = may_have_been_sent(&room, &transaction_id, &mut sent_updates).await;
        update(id, None, Step::Cancel);
        restore_recipe(id, if sent { None } else { recipe });
        // A failed upload that paused the queue holds back the messages
        // behind it until it is gone.
        resume_room_send_queue(&room);
    }
    Ok(aborted)
}

/// Whether the message of an upload that `abort` just cancelled may still
/// reach the room. `abort` also succeeds while the message itself is being
/// sent: the SDK then lets that request finish and redacts the message once,
/// which can fail. Such a message is still queued, or has a pending
/// redaction, or was reported sent on `sent_updates`, which must have been
/// subscribed before `abort`; the SDK takes those steps in that order.
async fn may_have_been_sent(
    room: &Room,
    transaction_id: &TransactionId,
    sent_updates: &mut broadcast::Receiver<SendQueueUpdate>,
) -> bool {
    let client = room.client();
    let store = client.state_store();
    let still_queued = match store.load_send_queue_requests(room.room_id()).await {
        Ok(requests) => requests
            .iter()
            .any(|request| request.transaction_id == transaction_id),
        Err(_) => return true,
    };
    if still_queued {
        return true;
    }
    let redaction_pending = match store.load_dependent_queued_requests(room.room_id()).await {
        Ok(dependents) => dependents.iter().any(|dependent| {
            dependent.parent_transaction_id == transaction_id
                && matches!(dependent.kind, DependentQueuedRequestKind::RedactEvent)
        }),
        Err(_) => return true,
    };
    if redaction_pending {
        return true;
    }
    loop {
        match sent_updates.try_recv() {
            Ok(SendQueueUpdate {
                update:
                    RoomSendQueueUpdate::SentEvent {
                        transaction_id: sent,
                        ..
                    },
                ..
            }) if sent == transaction_id => return true,
            Ok(_) => {}
            Err(TryRecvError::Empty | TryRecvError::Closed) => return false,
            Err(TryRecvError::Lagged(_)) => return true,
        }
    }
}

/// Hands back what [`cancel_transfer`] held back, and tells Dart whether the
/// upload can be retried now that it ended.
fn restore_recipe(id: &str, recipe: Option<UploadRecipe>) {
    let mut registry = transfer_registry();
    let Some(entry) = registry.entries.get_mut(id) else {
        return;
    };
    let phase = entry.machine.phase;
    if let Control::Upload(upload) = &mut entry.control
        && recipe.is_some()
        && phase != TransferPhase::Completed
    {
        upload.recipe = recipe;
    }
    if phase.is_final() {
        entry.throttle.sent(Instant::now());
        entry.emit(id);
        registry.trim_retry_copies(MAX_RETRY_COPIES_BYTES);
    }
}

/// Retries a failed transfer, or starts a cancelled one over. A failed
/// upload is still in the send queue, which resends that same request, so
/// the message cannot arrive twice. A cancelled upload goes in again as a
/// new message, unless its message may have been sent before the cancel took
/// hold; see [`may_have_been_sent`].
pub async fn retry_transfer(id: &str) -> HubResult<()> {
    check_issuing_session()?;
    enum Retry {
        Unwedge(SendHandle, Room),
        Requeue(Room, Box<UploadRecipe>),
        Restreamed,
        Download,
    }
    let retry = {
        let mut registry = transfer_registry();
        let Some(entry) = registry.entries.get_mut(id) else {
            return Err(HubError::not_found("The transfer is gone"));
        };
        let phase = entry.machine.phase;
        match &mut entry.control {
            Control::Upload(upload) if phase == TransferPhase::Failed => {
                entry.machine.restart(
                    initial_upload_phase(upload.is_encrypted),
                    entry.machine.total,
                );
                let retry = Retry::Unwedge(upload.handle.clone(), upload.room.clone());
                entry.throttle.sent(Instant::now());
                entry.emit(id);
                retry
            }
            Control::Upload(upload) if phase == TransferPhase::Cancelled => {
                match upload.recipe.take() {
                    Some(recipe) => Retry::Requeue(upload.room.clone(), Box::new(recipe)),
                    None => return Err(HubError::invalid("This upload cannot be retried")),
                }
            }
            Control::Upload(_) => return Ok(()),
            Control::Streamed(streamed) if phase == TransferPhase::Cancelled => Retry::Requeue(
                streamed.job.room.clone(),
                Box::new(streamed.job.recipe.clone()),
            ),
            Control::Streamed(streamed) if phase == TransferPhase::Failed => {
                // It may be waiting out a backoff.
                if let Some(task) = &streamed.task {
                    task.abort();
                }
                Retry::Restreamed
            }
            Control::Streamed(_) => return Ok(()),
            Control::Download(_) => Retry::Download,
        }
    };
    match retry {
        Retry::Unwedge(handle, room) => {
            if let Err(error) = handle.unwedge().await {
                update(
                    id,
                    None,
                    Step::Fail {
                        error: TransferError::from_error("Could not retry the upload", &error),
                        retries_automatically: false,
                    },
                );
                return Err(HubError::sdk("Could not retry the upload", &error));
            }
            resume_room_send_queue(&room);
            Ok(())
        }
        Retry::Requeue(room, recipe) => {
            let restore = (*recipe).clone();
            match requeue_upload(&room, *recipe).await {
                Ok(_) => {
                    transfer_registry().remove(id);
                    Ok(())
                }
                Err(error) => {
                    if let Some(Entry {
                        control: Control::Upload(upload),
                        ..
                    }) = transfer_registry().entries.get_mut(id)
                    {
                        upload.recipe = Some(restore);
                    }
                    Err(error)
                }
            }
        }
        Retry::Restreamed => {
            let mut registry = transfer_registry();
            let Some(entry) = registry.entries.get_mut(id) else {
                return Err(HubError::not_found("The transfer is gone"));
            };
            let Control::Streamed(streamed) = &entry.control else {
                return Ok(());
            };
            let job = streamed.job.clone();
            let Some(attempt) = entry
                .machine
                .restart(TransferPhase::Preparing, Some(job.size()))
            else {
                return Ok(());
            };
            entry.machine.apply(Some(attempt), job.resumed_step());
            entry.throttle.sent(Instant::now());
            entry.emit(id);
            set_pending_echo_state(&job.transaction_id, ChatMessageSendState::Sending);
            start_streamed_attempt(&mut registry, id, job, attempt);
            Ok(())
        }
        Retry::Download => {
            let mut registry = transfer_registry();
            let Some(entry) = registry.entries.get_mut(id) else {
                return Err(HubError::not_found("The transfer is gone"));
            };
            let Control::Download(download) = &entry.control else {
                return Ok(());
            };
            let (client, request) = (download.client.clone(), download.request.clone());
            let Some(attempt) = entry.machine.restart(TransferPhase::Preparing, None) else {
                return Ok(());
            };
            entry.throttle.sent(Instant::now());
            entry.emit(id);
            start_download_attempt(&mut registry, id, client, request, attempt);
            Ok(())
        }
    }
}

/// Forgets a transfer that is no longer running.
pub fn dismiss_transfer(id: &str) -> HubResult<()> {
    check_issuing_session()?;
    let mut registry = transfer_registry();
    if registry
        .entries
        .get(id)
        .is_some_and(|entry| entry.machine.phase.is_active())
    {
        return Err(HubError::invalid("A running transfer cannot be dismissed"));
    }
    registry.remove(id);
    Ok(())
}

#[cfg(test)]
pub(in crate::client) fn history(id: &str) -> Vec<TransferData> {
    transfer_registry()
        .entries
        .get(id)
        .map(|entry| entry.history.clone())
        .unwrap_or_default()
}

#[cfg(test)]
pub(in crate::client) fn snapshot(id: &str) -> Option<TransferData> {
    transfer_registry()
        .entries
        .get(id)
        .map(|entry| entry.data(id))
}

#[cfg(test)]
mod tests {
    use super::{Outcome, PROGRESS_INTERVAL, Step, Throttle, TransferError, TransferMachine};
    use crate::dto::{TransferFailure, TransferPhase};
    use crate::error::ErrorCode;
    use tokio::time::{Duration, Instant};

    #[test]
    fn a_failed_transfer_keeps_the_code_it_failed_with() {
        for code in ErrorCode::ALL {
            let kept = ErrorCode::from(TransferFailure::from(code));
            let expected = match code {
                ErrorCode::IncorrectPassword => ErrorCode::Forbidden,
                ErrorCode::UserDeactivated
                | ErrorCode::UserLocked
                | ErrorCode::LoginCancelled
                | ErrorCode::AccountExists
                | ErrorCode::RefreshTokensRequired
                | ErrorCode::NeedsSignIn
                | ErrorCode::WrongAccount
                | ErrorCode::FolderExists
                | ErrorCode::MetadataNotRemovable
                | ErrorCode::AddressInUse
                | ErrorCode::InvalidServerAddress
                | ErrorCode::ServerNotFound
                | ErrorCode::NotMatrixServer => ErrorCode::Invalid,
                ErrorCode::SyncKeepsFailing => ErrorCode::Unknown,
                code => code,
            };
            assert_eq!(kept, expected, "{code:?}");
        }
    }

    fn progress(phase: TransferPhase, transferred: u64) -> Step {
        Step::Progress {
            phase,
            transferred,
            total: Some(100),
        }
    }

    fn failure() -> Step {
        Step::Fail {
            error: TransferError::new(TransferFailure::Network, "offline"),
            retries_automatically: false,
        }
    }

    #[test]
    fn a_cancel_after_completion_is_ignored() {
        let mut machine = TransferMachine::new(TransferPhase::Preparing, Some(100));
        assert_eq!(machine.apply(None, Step::Complete), Outcome::Changed);
        assert_eq!(machine.apply(None, Step::Cancel), Outcome::Ignored);
        assert_eq!(machine.phase(), TransferPhase::Completed);
    }

    #[test]
    fn a_completion_after_cancelling_is_ignored() {
        let mut machine = TransferMachine::new(TransferPhase::Preparing, Some(100));
        machine.apply(None, progress(TransferPhase::Downloading, 40));
        assert_eq!(machine.apply(None, Step::Cancel), Outcome::Changed);
        assert_eq!(machine.apply(None, Step::Complete), Outcome::Ignored);
        assert_eq!(
            machine.apply(None, progress(TransferPhase::Saving, 100)),
            Outcome::Ignored
        );
        assert_eq!(machine.phase(), TransferPhase::Cancelled);
    }

    #[test]
    fn progress_within_a_phase_is_not_a_phase_change() {
        let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
        assert_eq!(
            machine.apply(None, progress(TransferPhase::Uploading, 10)),
            Outcome::Changed
        );
        assert_eq!(
            machine.apply(None, progress(TransferPhase::Uploading, 20)),
            Outcome::Progressed
        );
        assert_eq!(
            machine.apply(None, progress(TransferPhase::Uploading, 20)),
            Outcome::Ignored
        );
    }

    #[test]
    fn completion_fills_in_the_last_bytes() {
        let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
        machine.apply(None, progress(TransferPhase::Saving, 90));
        machine.apply(None, Step::Complete);
        assert_eq!(machine.transferred, 100);
    }

    #[test]
    fn a_failed_upload_recovers_when_the_send_queue_resumes_it() {
        let mut machine = TransferMachine::new(TransferPhase::Encrypting, Some(100));
        machine.apply(None, failure());
        assert_eq!(machine.phase(), TransferPhase::Failed);
        assert_eq!(
            machine.apply(None, progress(TransferPhase::Uploading, 5)),
            Outcome::Changed
        );
        assert_eq!(machine.error, None);
        machine.apply(None, Step::Complete);
        assert_eq!(machine.phase(), TransferPhase::Completed);
    }

    #[test]
    fn steps_of_an_earlier_attempt_are_ignored() {
        let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
        let first = machine.attempt();
        machine.apply(Some(first), Step::Cancel);
        let second = machine.restart(TransferPhase::Preparing, None);
        assert_eq!(second, Some(first + 1));
        assert_eq!(machine.apply(Some(first), Step::Complete), Outcome::Ignored);
        assert_eq!(machine.apply(Some(first), failure()), Outcome::Ignored);
        assert_eq!(machine.phase(), TransferPhase::Preparing);
        assert_eq!(
            machine.apply(second, progress(TransferPhase::Downloading, 1)),
            Outcome::Changed
        );
    }

    #[test]
    fn only_failed_or_cancelled_transfers_restart() {
        let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
        assert_eq!(machine.restart(TransferPhase::Preparing, None), None);
        machine.apply(None, Step::Complete);
        assert_eq!(machine.restart(TransferPhase::Preparing, None), None);

        let mut failed = TransferMachine::new(TransferPhase::Preparing, None);
        failed.apply(None, progress(TransferPhase::Downloading, 50));
        failed.apply(None, failure());
        assert_eq!(failed.restart(TransferPhase::Preparing, None), Some(1));
        assert_eq!(failed.transferred, 0);
        assert_eq!(failed.error, None);
    }

    #[test]
    fn progress_cannot_finish_a_transfer() {
        let mut machine = TransferMachine::new(TransferPhase::Preparing, None);
        assert_eq!(
            machine.apply(None, progress(TransferPhase::Completed, 100)),
            Outcome::Ignored
        );
        assert_eq!(machine.phase(), TransferPhase::Preparing);
    }

    #[test]
    fn the_throttle_holds_back_progress_for_a_tenth_of_a_second() {
        let start = Instant::now();
        let mut throttle = Throttle::default();
        assert!(throttle.on_progress(start));
        assert_eq!(throttle.due_at(), None);
        assert!(!throttle.on_progress(start + Duration::from_millis(30)));
        assert!(!throttle.on_progress(start + Duration::from_millis(60)));
        assert_eq!(throttle.due_at(), Some(start + PROGRESS_INTERVAL));
        throttle.sent(start + PROGRESS_INTERVAL);
        assert_eq!(throttle.due_at(), None);
        assert!(throttle.on_progress(start + PROGRESS_INTERVAL * 2));
    }

    #[test]
    fn a_thousand_reports_a_second_become_at_most_ten_events() {
        let start = Instant::now();
        let mut throttle = Throttle::default();
        let mut sent = 0;
        for millisecond in 0..1000 {
            let now = start + Duration::from_millis(millisecond);
            if throttle.due_at().is_some_and(|due_at| due_at <= now) {
                throttle.sent(now);
                sent += 1;
            }
            if throttle.on_progress(now) {
                sent += 1;
            }
        }
        assert!(sent <= 10, "{sent} events");
        assert!(sent >= 9, "{sent} events");
    }
}
