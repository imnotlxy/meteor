//! Attachment uploads and downloads that keep running while the user moves
//! between rooms: their progress, cancellation and retry.
//!
//! Every transfer is a [`TransferMachine`] in one registry per account.
//! Whatever reports on a transfer (the send queue, a download task, a command)
//! goes through [`Transfers::update`], which holds the registry lock while it
//! applies the step and emits the result. So a cancel and a completion that
//! race are ordered, and whichever comes second finds the transfer finished
//! and is ignored.

use super::{Emitter, downloads::DownloadRequest};
use crate::accounts::{AccountEvent, AccountTasks};
use crate::error::OpError;
use meteor_dto::{ErrorCode, TransferData, TransferDirection, TransferFailure, TransferPhase};
use meteor_net::NetError;
use ruma::{OwnedRoomId, OwnedTransactionId, TransactionId};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tokio::{
    task::AbortHandle,
    time::{Duration, Instant},
};

/// At most about ten progress events a second per transfer.
const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);
/// Finished transfers stay listed until dismissed, but not without bound.
const MAX_FINISHED_TRANSFERS: usize = 50;

/// Why a transfer failed, for [`Step::Fail`].
#[derive(Clone, Debug, PartialEq)]
pub(super) struct TransferError {
    pub failure: TransferFailure,
    pub message: String,
}

impl TransferError {
    pub(super) fn new(failure: TransferFailure, message: impl Into<String>) -> Self {
        Self {
            failure,
            message: message.into(),
        }
    }

    pub(super) fn from_net(context: &str, error: &NetError) -> Self {
        let failure = match error.is_signed_out() {
            true => TransferFailure::SignedOut,
            false => error.code().into(),
        };
        Self::new(failure, format!("{context}: {error}"))
    }
}

impl From<OpError> for TransferError {
    fn from(error: OpError) -> Self {
        Self::new(error.code.into(), error.message)
    }
}

impl From<TransferError> for OpError {
    fn from(error: TransferError) -> Self {
        Self::new(ErrorCode::from(error.failure), error.message)
    }
}

/// Something that happened to a transfer.
#[derive(Clone, Debug, PartialEq)]
pub(super) enum Step {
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
pub(super) enum Outcome {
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
pub(super) struct TransferMachine {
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
    pub(super) fn new(phase: TransferPhase, total: Option<u64>) -> Self {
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
    pub(super) fn apply(&mut self, attempt: Option<u32>, step: Step) -> Outcome {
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
    pub(super) fn restart(&mut self, phase: TransferPhase, total: Option<u64>) -> Option<u32> {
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

/// What it takes to start a download's next attempt, and its running one.
pub(super) struct DownloadControl {
    pub request: Arc<DownloadRequest>,
    pub task: Option<AbortHandle>,
}

/// An upload lives in the send queue, which runs it and takes it back.
pub(super) struct UploadControl {
    pub transaction_id: OwnedTransactionId,
    /// What it has in the outbox.
    pub folder: String,
    /// `false` once its message may have reached the room, so that going
    /// again could show it twice.
    pub can_requeue: bool,
    /// Its rows are safely in the send queue. Until then finding none says
    /// nothing about what became of them.
    pub in_queue: bool,
}

pub(super) enum Control {
    Upload(UploadControl),
    Download(DownloadControl),
}

struct Entry {
    /// Registration order, for pruning the oldest finished transfers.
    order: u64,
    room_id: OwnedRoomId,
    file_name: String,
    machine: TransferMachine,
    throttle: Throttle,
    control: Control,
}

impl Entry {
    fn data(&self, id: &str) -> TransferData {
        let phase = self.machine.phase;
        let (direction, transaction_id, media_source) = match &self.control {
            Control::Upload(upload) => (
                TransferDirection::Upload,
                Some(upload.transaction_id.to_string()),
                None,
            ),
            Control::Download(download) => (
                TransferDirection::Download,
                None,
                Some(download.request.media_source.clone()),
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
            can_retry: match (&self.control, phase) {
                (_, TransferPhase::Failed) => true,
                (Control::Upload(upload), TransferPhase::Cancelled) => upload.can_requeue,
                (Control::Download(_), TransferPhase::Cancelled) => true,
                _ => false,
            },
        }
    }

    fn stop_task(&self) {
        if let Control::Download(DownloadControl {
            task: Some(task), ..
        }) = &self.control
        {
            task.abort();
        }
    }
}

#[derive(Default)]
struct Registry {
    entries: HashMap<String, Entry>,
    next_order: u64,
    flusher_running: bool,
}

/// The transfers of one account.
#[derive(Clone)]
pub(super) struct Transfers {
    inner: Arc<Shared>,
}

struct Shared {
    registry: Mutex<Registry>,
    emitter: Emitter,
    tasks: AccountTasks,
    outbox: PathBuf,
}

impl Transfers {
    pub(super) fn new(emitter: Emitter, tasks: AccountTasks, outbox: PathBuf) -> Self {
        Self {
            inner: Arc::new(Shared {
                registry: Mutex::default(),
                emitter,
                tasks,
                outbox,
            }),
        }
    }

    fn registry(&self) -> MutexGuard<'_, Registry> {
        self.inner
            .registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    fn emit(&self, id: &str, entry: &Entry) {
        self.inner
            .emitter
            .emit(AccountEvent::TransferUpdated(entry.data(id)));
    }

    pub(super) fn insert(
        &self,
        id: String,
        room_id: OwnedRoomId,
        file_name: String,
        machine: TransferMachine,
        control: Control,
    ) {
        let mut registry = self.registry();
        let order = registry.next_order;
        registry.next_order += 1;
        let mut entry = Entry {
            order,
            room_id,
            file_name,
            machine,
            throttle: Throttle::default(),
            control,
        };
        entry.throttle.sent(Instant::now());
        self.emit(&id, &entry);
        registry.entries.insert(id, entry);
        self.prune_finished(&mut registry);
    }

    fn prune_finished(&self, registry: &mut Registry) {
        let mut finished: Vec<(u64, String)> = registry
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
            self.remove_entry(registry, &id);
        }
    }

    fn remove_entry(&self, registry: &mut Registry, id: &str) -> Option<Entry> {
        let entry = registry.entries.remove(id)?;
        entry.stop_task();
        // A cancelled upload keeps its bytes for as long as it can be retried.
        if let Control::Upload(upload) = &entry.control
            && entry.machine.phase == TransferPhase::Cancelled
        {
            let folder = self.inner.outbox.join(&upload.folder);
            self.inner.tasks.spawn(async move {
                let _ = tokio::fs::remove_dir_all(folder).await;
            });
        }
        self.inner
            .emitter
            .emit(AccountEvent::TransferRemoved(id.to_owned()));
        Some(entry)
    }

    fn ensure_flusher(&self, registry: &mut Registry) {
        if registry.flusher_running {
            return;
        }
        registry.flusher_running = true;
        let transfers = self.clone();
        self.inner
            .tasks
            .spawn(async move { transfers.flush_pending_progress().await });
    }

    /// Sends progress the throttle held back once it is due, then stops when
    /// nothing is pending.
    async fn flush_pending_progress(self) {
        loop {
            let next_due = {
                let mut registry = self.registry();
                let now = Instant::now();
                let mut next_due: Option<Instant> = None;
                for (id, entry) in registry.entries.iter_mut() {
                    match entry.throttle.due_at() {
                        Some(due_at) if due_at <= now => {
                            entry.throttle.sent(now);
                            self.emit(id, entry);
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

    /// Applies `step` to the transfer and tells Dart, returning what it did
    /// and the transfer's phase afterwards, or `None` once it is gone.
    pub(super) fn update(
        &self,
        id: &str,
        attempt: Option<u32>,
        step: Step,
    ) -> Option<(Outcome, TransferPhase)> {
        let mut registry = self.registry();
        let entry = registry.entries.get_mut(id)?;
        let outcome = entry.machine.apply(attempt, step);
        let phase = entry.machine.phase;
        let now = Instant::now();
        let mut held_back = false;
        match outcome {
            Outcome::Changed => {
                entry.throttle.sent(now);
                self.emit(id, entry);
            }
            Outcome::Progressed => {
                if entry.throttle.on_progress(now) {
                    self.emit(id, entry);
                } else {
                    held_back = true;
                }
            }
            Outcome::Ignored => {}
        }
        if held_back {
            self.ensure_flusher(&mut registry);
        }
        if phase.is_final() {
            self.prune_finished(&mut registry);
        }
        Some((outcome, phase))
    }

    /// Whether the task working on `attempt` should keep going.
    pub(super) fn is_current_attempt(&self, id: &str, attempt: u32) -> bool {
        self.registry().entries.get(id).is_some_and(|entry| {
            entry.machine.attempt == attempt && !entry.machine.phase.is_final()
        })
    }

    pub(super) fn set_task(&self, id: &str, attempt: u32, task: AbortHandle) {
        let mut registry = self.registry();
        let Some(entry) = registry.entries.get_mut(id) else {
            task.abort();
            return;
        };
        if entry.machine.attempt != attempt || entry.machine.phase.is_final() {
            return;
        }
        if let Control::Download(download) = &mut entry.control {
            download.task = Some(task);
        }
    }

    /// In the order they started, for a Dart isolate that starts over after a
    /// hot restart.
    pub(super) fn list(&self) -> Vec<TransferData> {
        let registry = self.registry();
        let mut entries: Vec<(&String, &Entry)> = registry.entries.iter().collect();
        entries.sort_unstable_by_key(|(_, entry)| entry.order);
        entries
            .into_iter()
            .map(|(id, entry)| entry.data(id))
            .collect()
    }

    pub(super) fn direction(&self, id: &str) -> Option<Direction> {
        match &self.registry().entries.get(id)?.control {
            Control::Upload(upload) => Some(Direction::Upload(upload.transaction_id.clone())),
            Control::Download(_) => Some(Direction::Download),
        }
    }

    /// Stops a download, whose task goes with it. `false` once there is
    /// nothing left to cancel.
    pub(super) fn cancel_download(&self, id: &str) -> bool {
        let mut registry = self.registry();
        let Some(entry) = registry.entries.get_mut(id) else {
            return false;
        };
        if !entry.data(id).can_cancel || entry.machine.apply(None, Step::Cancel) != Outcome::Changed
        {
            return false;
        }
        entry.stop_task();
        entry.throttle.sent(Instant::now());
        self.emit(id, entry);
        self.prune_finished(&mut registry);
        true
    }

    pub(super) fn phase(&self, id: &str) -> Option<TransferPhase> {
        Some(self.registry().entries.get(id)?.machine.phase)
    }

    /// The messages of the uploads that have not ended and that the queue
    /// knows of.
    pub(super) fn active_uploads(&self) -> Vec<OwnedTransactionId> {
        let registry = self.registry();
        let running = registry
            .entries
            .values()
            .filter(|entry| !entry.machine.phase.is_final());
        let uploads = running.filter_map(|entry| match &entry.control {
            Control::Upload(upload) if upload.in_queue => Some(upload.transaction_id.clone()),
            Control::Upload(_) | Control::Download(_) => None,
        });
        uploads.collect()
    }

    pub(super) fn mark_in_queue(&self, id: &str) {
        if let Some(Entry {
            control: Control::Upload(upload),
            ..
        }) = self.registry().entries.get_mut(id)
        {
            upload.in_queue = true;
        }
    }

    pub(super) fn is_cancelled(&self, id: &str) -> bool {
        self.phase(id) == Some(TransferPhase::Cancelled)
    }

    /// What an upload keeps in the outbox.
    pub(super) fn folder_of_upload(&self, id: &str) -> Option<String> {
        match &self.registry().entries.get(id)?.control {
            Control::Upload(upload) => Some(upload.folder.clone()),
            Control::Download(_) => None,
        }
    }

    /// Ends an upload the send queue gave back. `false` if it was over.
    pub(super) fn cancel_upload(&self, id: &str, can_requeue: bool) -> bool {
        let mut registry = self.registry();
        let Some(entry) = registry.entries.get_mut(id) else {
            return false;
        };
        if let Control::Upload(upload) = &mut entry.control {
            upload.can_requeue &= can_requeue;
        }
        if entry.machine.apply(None, Step::Cancel) != Outcome::Changed {
            return false;
        }
        entry.throttle.sent(Instant::now());
        self.emit(id, entry);
        self.prune_finished(&mut registry);
        true
    }

    /// The next attempt of an upload that failed, which only the send queue
    /// takes up again, unlike a cancelled one.
    pub(super) fn restart_failed(&self, id: &str, phase: TransferPhase) {
        if self.phase(id) == Some(TransferPhase::Failed) {
            self.restart(id, phase);
        }
    }

    /// Takes an entry out for good, as something else now stands for it.
    pub(super) fn replace(&self, id: &str) {
        let mut registry = self.registry();
        if let Some(entry) = registry.entries.remove(id) {
            entry.stop_task();
            self.inner
                .emitter
                .emit(AccountEvent::TransferRemoved(id.to_owned()));
        }
    }

    /// The next attempt of a failed or cancelled download.
    pub(super) fn restart(&self, id: &str, phase: TransferPhase) -> Option<u32> {
        let mut registry = self.registry();
        let entry = registry.entries.get_mut(id)?;
        let total = entry.machine.total;
        let attempt = entry.machine.restart(phase, total)?;
        entry.stop_task();
        entry.throttle.sent(Instant::now());
        self.emit(id, entry);
        Some(attempt)
    }

    /// Forgets a transfer that is no longer running.
    pub(super) fn dismiss(&self, id: &str) -> Result<(), OpError> {
        let mut registry = self.registry();
        if registry
            .entries
            .get(id)
            .is_some_and(|entry| entry.machine.phase.is_active())
        {
            return Err(OpError::invalid("A running transfer cannot be dismissed"));
        }
        self.remove_entry(&mut registry, id);
        Ok(())
    }

    pub(super) fn download_request(&self, id: &str) -> Option<Arc<DownloadRequest>> {
        match &self.registry().entries.get(id)?.control {
            Control::Download(download) => Some(download.request.clone()),
            Control::Upload(_) => None,
        }
    }

    pub(super) fn snapshot(&self, id: &str) -> Option<TransferData> {
        let registry = self.registry();
        registry.entries.get(id).map(|entry| entry.data(id))
    }
}

/// What a command on a transfer has to deal with.
pub(super) enum Direction {
    Upload(OwnedTransactionId),
    Download,
}

pub(super) fn upload_id(transaction_id: &TransactionId) -> String {
    format!("upload:{transaction_id}")
}

#[cfg(test)]
#[path = "transfers_tests.rs"]
mod tests;
