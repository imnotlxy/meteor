//! Sliding sync lifecycle: runs the SDK's `SyncService`, maps its state onto
//! the coarse `SyncStatusData` shown in the room list header, and hooks
//! post-sync work (send queue recovery, read receipt retries, room list
//! refreshes, in-room verification replies) onto its state and room updates.
//!
//! `SyncService` runs in offline mode: after a failed request it polls
//! `/versions` and resumes as soon as the server answers, so a transient
//! timeout never turns into a long backoff.

use crate::client::search_index::spawn_search_indexer;
use crate::client::session::registry;
use crate::client::session::registry::{Session, SessionGuard, SessionLocal};
use crate::client::{
    describe_error,
    encryption::verification_sync::VerificationSync,
    image_packs::packs::{emit_all_image_packs_changed, emit_image_pack_changes},
    messages::send_queue::resume_all_send_queues,
    rooms::discovery::emit_own_membership_changes,
    rooms::left_elsewhere::{LeftElsewhereChecks, spawn_room_count_watcher},
    rooms::list::request_room_list_refresh,
    rooms::members::forget_changed_members,
    rooms::profile::emit_room_details_changes,
    session::lifecycle::{check_issuing_session, current_session, issuing_session},
    session::tasks::SessionTasks,
    timeline::read_receipt_retries::{
        forget_failed_read_receipts_of_left_rooms, retry_failed_read_receipts,
    },
};
use crate::dto::{SyncState, SyncStatusData};
use crate::error::{ErrorCode, HubError, HubResult, categorize};
use crate::ffi::events;
use eyeball::Subscriber;
use matrix_sdk::{
    Client,
    config::RequestConfig,
    ruma::{OwnedRoomId, RoomId, api::SupportedVersions},
    sliding_sync::VersionBuilder as SlidingSyncVersionBuilder,
};
use matrix_sdk_ui::{
    room_list_service::State as RoomListState,
    sync_service::{State as ServiceState, SyncService},
};
use std::{
    collections::{BTreeSet, VecDeque},
    future::Future,
    sync::{Arc, Mutex},
};
use tokio::{
    sync::{Notify, broadcast::error::RecvError, mpsc, watch},
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

static RUNNING_SYNC: SessionLocal<parking_lot::Mutex<Option<RunningSync>>> =
    SessionLocal::new(|| parking_lot::Mutex::new(None));
static SYNC_STATUS: SessionLocal<Mutex<SyncStatusData>> =
    SessionLocal::new(|| Mutex::new(SyncStatusData::without_error(SyncState::Updating)));
static SYNC_RETRY_NOW: SessionLocal<Notify> = SessionLocal::new(Notify::new);
/// Bumped whenever sync is up to date again after failing.
static SYNC_RECOVERIES: SessionLocal<watch::Sender<u64>> =
    SessionLocal::new(|| watch::channel(0).0);
static SYNC_STATES: SessionLocal<watch::Sender<SyncState>> =
    SessionLocal::new(|| watch::channel(SyncState::Updating).0);
const MAX_OPENED_ROOMS: usize = 5;

/// Everything that runs for the current session: its tasks, among them the
/// sync supervisor, and once built the sync service they drive.
struct RunningSync {
    session: u64,
    tasks: SessionTasks,
    service: Option<SyncHandles>,
}

#[derive(Clone)]
struct SyncHandles {
    subscriptions: Arc<RoomSubscriptions>,
    verification: Arc<VerificationSync>,
}

fn running_sync() -> SessionGuard<Option<RunningSync>> {
    RUNNING_SYNC.current().lock_arc()
}

fn sync_handles() -> Option<SyncHandles> {
    running_sync().as_ref()?.service.clone()
}

/// The tasks of `session`, as long as it runs; `None` once it has ended, so
/// nothing can be spawned for an ended session into the next one's tasks.
pub(in crate::client) fn tasks_of_session(session: u64) -> Option<SessionTasks> {
    running_sync()
        .as_ref()
        .filter(|running| running.session == session)
        .map(|running| running.tasks.clone())
}

/// The tasks of the session the running command was issued in.
pub(in crate::client) fn command_tasks() -> HubResult<SessionTasks> {
    tasks_of_session(issuing_session().unwrap_or_else(current_session)).ok_or_else(|| {
        HubError::new(
            ErrorCode::SessionEnded,
            "The session the command was issued in has ended",
        )
    })
}

/// Offline mode covers network failures; these only apply when the service
/// stops on its own (e.g. a supervisor error) and must be restarted by us.
const RESTART_BASE_DELAY: Duration = Duration::from_secs(1);
const RESTART_MAX_DELAY: Duration = Duration::from_secs(10);
const OFFLINE_PROBE_TIMEOUT: Duration = Duration::from_secs(10);
/// Sync can fail several times a second while `/versions` still answers.
const OFFLINE_PROBE_INTERVAL: Duration = Duration::from_secs(5);

pub(in crate::client) const SLIDING_SYNC_UNSUPPORTED: &str = "This homeserver does not support sliding sync \
     (MSC4186), which Meteor requires. Ask the server admin to enable it or use another server.";
const SYNC_KEEPS_FAILING_DETAILS: &str =
    "The homeserver is reachable, but its sync requests keep failing.";
/// Entering offline mode this often without the room list catching up in
/// between means `/versions` answers while sync itself fails.
const REPEATED_OFFLINE_ENTRIES: u32 = 2;

fn set_sync_status(status: SyncStatusData) {
    let sync_status = SYNC_STATUS.current();
    let mut current = sync_status
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if *current == status {
        return;
    }
    *current = status.clone();
    drop(current);
    SYNC_STATES.current().send_if_modified(|state| {
        let changed = *state != status.state;
        *state = status.state;
        changed
    });
    if status.state == SyncState::Connecting {
        crate::client::rooms::typing::clear_typing_users();
    }
    events::sync_state(&registry::running(), &status);
}

fn set_sync_state(state: SyncState) {
    set_sync_status(SyncStatusData::without_error(state));
}

pub fn current_sync_state() -> SyncStatusData {
    SYNC_STATUS
        .current()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
}

pub(in crate::client) fn emit_current_sync_state() {
    events::sync_state(&registry::running(), &current_sync_state());
}

/// Changes whenever sync is up to date again after failing, e.g. once the
/// network is back.
pub(in crate::client) fn subscribe_to_sync_recoveries() -> watch::Receiver<u64> {
    SYNC_RECOVERIES.current().subscribe()
}

/// Follows the state of sync in `session`, which tells whether it is worth
/// asking the server for anything that can wait.
pub(in crate::client) fn subscribe_to_sync_states(session: &Session) -> watch::Receiver<SyncState> {
    SYNC_STATES.of(session).subscribe()
}

#[cfg(test)]
pub(in crate::client) fn announce_sync_recovery_for_tests() {
    SYNC_RECOVERIES
        .current()
        .send_modify(|recoveries| *recoveries += 1);
}

#[cfg(test)]
pub(in crate::client) fn set_sync_state_for_tests(state: SyncState) {
    SYNC_STATES.current().send_replace(state);
}

/// Leaves offline mode or skips a pending restart delay and syncs right away.
/// A request made while the supervisor is busy, e.g. restarting, is kept
/// until it next waits rather than lost.
pub fn retry_sync_now() {
    SYNC_RETRY_NOW.current().notify_one();
}

fn unix_millis_after(delay: Duration) -> u64 {
    (std::time::SystemTime::now() + delay)
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since_epoch| {
            u64::try_from(since_epoch.as_millis()).unwrap_or(u64::MAX)
        })
}

pub(in crate::client) fn supports_sliding_sync(versions: &SupportedVersions) -> bool {
    SlidingSyncVersionBuilder::DiscoverNative
        .build(Some(versions))
        .is_ok()
}

/// Fails with a user-facing message when the server is reachable but lacks
/// native sliding sync, so login stops before a session is created.
pub(in crate::client) async fn ensure_sliding_sync_supported(client: &Client) -> HubResult<()> {
    let versions = client
        .supported_versions()
        .await
        .map_err(|error| HubError::server_address("Failed to query server versions", &error))?;
    if supports_sliding_sync(&versions) {
        Ok(())
    } else {
        Err(HubError::new(
            ErrorCode::Unsupported,
            SLIDING_SYNC_UNSUPPORTED,
        ))
    }
}

/// Ends whatever still runs for `session`, then tracks its tasks, which start
/// sync with [`start_sync_service`].
pub(in crate::client) async fn start_running_sync(session: &Session) -> SessionTasks {
    stop_running_sync(session).await;
    let tasks = SessionTasks::new();
    *RUNNING_SYNC.of(session).lock() = Some(RunningSync {
        session: session.id(),
        tasks: tasks.clone(),
        service: None,
    });
    tasks
}

/// The only way the sync and tasks of `session` end: returns once all of them
/// have finished, so none can restart the sync service or act on the ended
/// session afterwards. Names the session because whoever ends one may have
/// been issued in another.
pub(in crate::client) async fn stop_running_sync(session: &Session) {
    let running = RUNNING_SYNC.of(session).lock().take();
    if let Some(running) = running {
        running.tasks.end().await;
    }
}

/// Starts syncing as one of `tasks`, the ones [`start_running_sync`] returned.
pub(in crate::client) async fn start_sync_service(
    client: Arc<Client>,
    left_elsewhere: LeftElsewhereChecks,
    tasks: &SessionTasks,
) -> HubResult<()> {
    set_sync_state(SyncState::Updating);

    // The SDK keeps the room list's sync position in the crypto store, so it
    // outlives a rebuilt state store, and the server would go on sending only
    // what changed since: the rooms would never come back. Deciding by the
    // empty store also covers a rebuild interrupted before getting here, and an
    // account that really has no rooms has nothing to fetch again. The position
    // left behind is harmless from then on, as an old position only repeats
    // what the store has by then.
    let service = SyncService::builder((*client).clone())
        .with_offline_mode()
        .with_share_pos(!client.rooms().is_empty())
        .build()
        .await
        .map(Arc::new)
        .map_err(|error| HubError::sdk("Failed to start sync", &error))?;
    let subscriptions = Arc::new(RoomSubscriptions::new(service.clone()));
    let verification = VerificationSync::start(
        (*client).clone(),
        subscriptions.clone(),
        current_session(),
        tasks,
    );
    if let Some(running) = running_sync().as_mut()
        && !running.tasks.is_ended()
    {
        running.service = Some(SyncHandles {
            subscriptions,
            verification: verification.clone(),
        });
    }

    crate::client::rooms::typing::spawn_typing_listener(&client, tasks);
    spawn_room_update_listener(&client, verification, tasks);
    spawn_search_indexer(client.clone(), registry::running(), tasks);
    spawn_room_count_watcher(client.clone(), service.clone(), left_elsewhere, tasks);
    tasks.spawn_winding_down(run_sync_service(client, service, tasks.clone()));
    Ok(())
}

#[cfg(test)]
pub(in crate::client) fn running_sync_service_for_tests() -> Option<Arc<SyncService>> {
    Some(sync_handles()?.subscriptions.service.clone())
}

/// The running session's verification bookkeeping, as seen by the session the
/// running command was issued in.
pub(in crate::client) async fn current_verification_sync() -> Option<Arc<VerificationSync>> {
    let verification = sync_handles()?.verification;
    check_issuing_session().ok()?;
    Some(verification)
}

/// Gives an opened room the full room subscription (more timeline events and
/// extra state such as pinned events) instead of the room list's one event.
pub(in crate::client) async fn subscribe_to_room(room_id: &RoomId) {
    let Some(SyncHandles { subscriptions, .. }) = sync_handles() else {
        return;
    };
    // The service taken above may already be the next account's.
    if check_issuing_session().is_err() {
        return;
    }
    subscriptions.open(room_id).await;
}

/// The rooms one sync service keeps room subscriptions for. The SDK replaces
/// all room subscriptions on every change, so each change submits the union
/// of every reason a room is subscribed for; otherwise opening a room would
/// drop a room whose verification is still under way.
pub(in crate::client) struct RoomSubscriptions {
    service: Arc<SyncService>,
    /// Held while submitting so that submissions reach the SDK in the order
    /// their changes were made.
    rooms: tokio::sync::Mutex<SubscribedRooms>,
}

impl RoomSubscriptions {
    pub(in crate::client) fn new(service: Arc<SyncService>) -> Self {
        Self {
            service,
            rooms: tokio::sync::Mutex::new(SubscribedRooms::default()),
        }
    }

    pub(in crate::client) async fn open(&self, room_id: &RoomId) {
        self.change(|rooms| rooms.open(room_id)).await;
    }

    /// Keeps the rooms `pinned` returns subscribed, however many rooms are
    /// opened meanwhile. `pinned` is called while the subscriptions are
    /// locked.
    pub(in crate::client) async fn set_pinned(
        &self,
        pinned: impl FnOnce() -> BTreeSet<OwnedRoomId>,
    ) {
        self.change(|rooms| rooms.pinned = pinned()).await;
    }

    #[cfg(test)]
    pub(in crate::client) async fn pinned_for_tests(&self) -> BTreeSet<OwnedRoomId> {
        self.rooms.lock().await.pinned.clone()
    }

    async fn change(&self, change: impl FnOnce(&mut SubscribedRooms)) {
        let mut rooms = self.rooms.lock().await;
        change(&mut rooms);
        let Some(room_ids) = rooms.take_changed_union() else {
            return;
        };
        let room_id_refs: Vec<&RoomId> = room_ids.iter().map(|id| id.as_ref()).collect();
        self.service
            .room_list_service()
            .subscribe_to_rooms(&room_id_refs)
            .await;
    }
}

#[derive(Default)]
struct SubscribedRooms {
    /// Rooms opened most recently first; all of them keep a room subscription
    /// so switching between a few conversations does not leave timeline gaps.
    opened: VecDeque<OwnedRoomId>,
    pinned: BTreeSet<OwnedRoomId>,
    submitted: BTreeSet<OwnedRoomId>,
}

impl SubscribedRooms {
    fn open(&mut self, room_id: &RoomId) {
        self.opened.retain(|opened| opened != room_id);
        self.opened.push_front(room_id.to_owned());
        self.opened.truncate(MAX_OPENED_ROOMS);
    }

    /// The rooms to subscribe to, unless they are the ones submitted last.
    fn take_changed_union(&mut self) -> Option<BTreeSet<OwnedRoomId>> {
        let union: BTreeSet<OwnedRoomId> =
            self.opened.iter().chain(&self.pinned).cloned().collect();
        if union == self.submitted {
            return None;
        }
        self.submitted = union.clone();
        Some(union)
    }
}

/// Every processed sync response broadcasts its room updates, which is the
/// sliding sync counterpart of the old "after each `/sync`" hook.
fn spawn_room_update_listener(
    client: &Client,
    verification: Arc<VerificationSync>,
    tasks: &SessionTasks,
) {
    let mut updates = client.subscribe_to_all_room_updates();
    let client = client.clone();
    tasks.spawn(async move {
        loop {
            match updates.recv().await {
                Ok(updates) => {
                    verification.on_room_updates(&updates).await;
                    // Before telling open member lists to reload, so that
                    // they fetch the changed members.
                    forget_changed_members(&client, &updates);
                    emit_room_details_changes(&updates);
                    emit_image_pack_changes(&updates);
                    emit_own_membership_changes(&client, &updates);
                    forget_failed_read_receipts_of_left_rooms(
                        updates.left.keys().map(AsRef::as_ref),
                    );
                    crate::client::rooms::typing::clear_typing_users_of_left_rooms(
                        updates.left.keys().map(AsRef::as_ref),
                    );
                    request_room_list_refresh();
                    retry_failed_read_receipts(false);
                }
                Err(RecvError::Lagged(_)) => {
                    verification.on_missed_room_updates();
                    emit_all_image_packs_changed();
                    request_room_list_refresh();
                    retry_failed_read_receipts(false);
                }
                Err(RecvError::Closed) => break,
            }
        }
    });
}

/// Restored sessions skip the login-time check, so a server that dropped
/// sliding sync is reported here instead of silently never syncing.
async fn wait_until_sliding_sync_supported(client: &Client) {
    loop {
        // Unreachable servers are handled by offline mode once syncing.
        let Ok(versions) = client.supported_versions().await else {
            return;
        };
        if supports_sliding_sync(&versions) {
            return;
        }
        set_sync_status(SyncStatusData {
            state: SyncState::Connecting,
            error_code: Some(ErrorCode::Unsupported),
            error_details: Some(SLIDING_SYNC_UNSUPPORTED.to_owned()),
            retry_at_millis: None,
            persistent: true,
        });
        SYNC_RETRY_NOW.current().notified().await;
        let _ = client.reset_supported_versions().await;
    }
}

/// What the room list header should show for the given service states.
fn steady_sync_state(service: &ServiceState, room_list: &RoomListState) -> Option<SyncState> {
    match service {
        ServiceState::Running if matches!(room_list, RoomListState::Running) => {
            Some(SyncState::Idle)
        }
        ServiceState::Running => Some(SyncState::Updating),
        ServiceState::Offline => Some(SyncState::Connecting),
        ServiceState::Idle | ServiceState::Terminated | ServiceState::Error(_) => None,
    }
}

fn restart_delay(attempt: u32) -> Duration {
    RESTART_BASE_DELAY
        .saturating_mul(1u32.checked_shl(attempt).unwrap_or(u32::MAX))
        .min(RESTART_MAX_DELAY)
}

/// The category and the full description of why sync fails.
type Cause = (ErrorCode, String);

/// Where offline probes send the cause they found, by probe generation.
type ProbeResults = mpsc::UnboundedSender<(u64, Option<Cause>)>;

/// Why sync is offline: the probed cause if the server is unreachable,
/// otherwise a generic note once sync has failed repeatedly against a server
/// that still answers `/versions`.
fn offline_cause(probed: Option<&Cause>, offline_entries: u32) -> Option<Cause> {
    probed.cloned().or_else(|| {
        (offline_entries >= REPEATED_OFFLINE_ENTRIES).then(|| {
            (
                ErrorCode::SyncKeepsFailing,
                SYNC_KEEPS_FAILING_DETAILS.to_owned(),
            )
        })
    })
}

/// The SDK drops the sync error when it enters offline mode, so ask the
/// server ourselves to tell the user why it is unreachable. Sends `None` as
/// the cause when the server answers.
fn spawn_offline_probe(
    client: Arc<Client>,
    generation: u64,
    results: ProbeResults,
    tasks: &SessionTasks,
) {
    tasks.spawn(async move {
        let config = RequestConfig::new()
            .disable_retry()
            .timeout(OFFLINE_PROBE_TIMEOUT);
        let cause = client
            .fetch_server_versions(Some(config))
            .await
            .err()
            .map(|error| (categorize(&error), describe_error(&error)));
        let _ = results.send((generation, cause));
    });
}

/// Whether going from the `previous` to the `next` service state the
/// supervisor saw means that sync went offline. The SDK sets `Running` again
/// only when it starts or leaves offline mode, and a subscriber sees only the
/// latest of several quick changes, so seeing `Running` once more means that
/// sync went offline and back in between.
fn entered_offline(previous: &ServiceState, next: &ServiceState) -> bool {
    match next {
        ServiceState::Offline => !matches!(previous, ServiceState::Offline),
        ServiceState::Running => matches!(previous, ServiceState::Running),
        ServiceState::Idle | ServiceState::Terminated | ServiceState::Error(_) => false,
    }
}

/// Where sync stands since it was last up to date.
enum Phase {
    /// Up to date, or starting without having failed yet.
    Healthy,
    /// Failed since it was last up to date, and not caught up yet.
    Recovering(Failures),
    /// The service stopped on its own and is started again at `at`.
    RestartDue { failures: Failures, at: Instant },
}

#[derive(Default)]
struct Failures {
    /// Lengthens the delay of the next restart.
    restarts: u32,
    offline_entries: u32,
    /// The latest probe, whose answer is the only one that counts.
    probe: Option<Probe>,
}

struct Probe {
    generation: u64,
    started_at: Instant,
    cause: Option<Cause>,
}

/// What the supervisor reports after taking in a change.
#[derive(Debug, PartialEq)]
struct Report {
    /// `None` keeps the status shown.
    status: Option<SyncStatusData>,
    /// Sync is up to date again after failing.
    recovered: bool,
}

/// The decisions of the sync supervisor, apart from the service it drives so
/// that they can be tested on their own.
struct SupervisorState {
    phase: Phase,
    /// The service state seen last. Every change is taken in from the
    /// service's state stream, so none is missed while the supervisor is busy
    /// elsewhere, e.g. restarting the service.
    observed: ServiceState,
    probes_started: u64,
}

impl SupervisorState {
    fn new(observed: ServiceState) -> Self {
        Self {
            phase: Phase::Healthy,
            observed,
            probes_started: 0,
        }
    }

    fn failures_mut(&mut self) -> Option<&mut Failures> {
        match &mut self.phase {
            Phase::Healthy => None,
            Phase::Recovering(failures) | Phase::RestartDue { failures, .. } => Some(failures),
        }
    }

    fn failing(&mut self) -> &mut Failures {
        if matches!(self.phase, Phase::Healthy) {
            self.phase = Phase::Recovering(Failures::default());
        }
        match &mut self.phase {
            Phase::Recovering(failures) | Phase::RestartDue { failures, .. } => failures,
            Phase::Healthy => unreachable!("left just above"),
        }
    }

    /// Takes in the next service state seen. Returns the generation of the
    /// offline probe to start, if any.
    fn on_service_state(&mut self, next: ServiceState, now: Instant) -> Option<u64> {
        let went_offline = entered_offline(&self.observed, &next);
        self.observed = next;
        if !went_offline {
            return None;
        }
        let generation = self.probes_started + 1;
        let failures = self.failing();
        failures.offline_entries = failures.offline_entries.saturating_add(1);
        if failures
            .probe
            .as_ref()
            .is_some_and(|probe| now.duration_since(probe.started_at) < OFFLINE_PROBE_INTERVAL)
        {
            return None;
        }
        failures.probe = Some(Probe {
            generation,
            started_at: now,
            cause: None,
        });
        self.probes_started = generation;
        Some(generation)
    }

    /// Answers of earlier probes, or of probes from before sync was last up
    /// to date, are stale and dropped.
    fn on_probe_result(&mut self, generation: u64, cause: Option<Cause>) {
        if let Some(probe) = self
            .failures_mut()
            .and_then(|failures| failures.probe.as_mut())
            .filter(|probe| probe.generation == generation)
        {
            probe.cause = cause;
        }
    }

    fn report(&mut self, room_list: &RoomListState, now: Instant) -> Report {
        let offline = matches!(self.observed, ServiceState::Offline);
        match steady_sync_state(&self.observed, room_list) {
            Some(SyncState::Idle) => {
                let recovered = !matches!(self.phase, Phase::Healthy);
                self.phase = Phase::Healthy;
                Report {
                    status: Some(SyncStatusData::without_error(SyncState::Idle)),
                    recovered,
                }
            }
            // Leaving offline mode only to fail again would otherwise flip
            // the header between Updating and Connecting without a cause.
            Some(SyncState::Connecting | SyncState::Updating)
                if offline
                    || self.failures_mut().is_some_and(|failures| {
                        failures.offline_entries >= REPEATED_OFFLINE_ENTRIES
                    }) =>
            {
                let failures = self.failing();
                let probed = failures
                    .probe
                    .as_ref()
                    .and_then(|probe| probe.cause.as_ref());
                let (error_code, error_details) =
                    offline_cause(probed, failures.offline_entries).unzip();
                Report {
                    status: Some(SyncStatusData {
                        state: SyncState::Connecting,
                        error_code,
                        error_details,
                        retry_at_millis: None,
                        persistent: false,
                    }),
                    recovered: false,
                }
            }
            Some(state) => Report {
                status: Some(SyncStatusData::without_error(state)),
                recovered: false,
            },
            None => Report {
                status: self.schedule_restart(now),
                recovered: false,
            },
        }
    }

    fn schedule_restart(&mut self, now: Instant) -> Option<SyncStatusData> {
        let mut failures = match std::mem::replace(&mut self.phase, Phase::Healthy) {
            Phase::Healthy => Failures::default(),
            Phase::Recovering(failures) => failures,
            due @ Phase::RestartDue { .. } => {
                self.phase = due;
                return None;
            }
        };
        let delay = restart_delay(failures.restarts);
        failures.restarts = failures.restarts.saturating_add(1);
        self.phase = Phase::RestartDue {
            failures,
            at: now + delay,
        };
        let (error_code, error_details) = match &self.observed {
            ServiceState::Error(error) => (
                Some(categorize(error.as_ref())),
                Some(describe_error(error.as_ref())),
            ),
            _ => (None, None),
        };
        Some(SyncStatusData {
            state: SyncState::Connecting,
            error_code,
            error_details,
            retry_at_millis: Some(unix_millis_after(delay)),
            persistent: false,
        })
    }

    fn restart_at(&self) -> Option<Instant> {
        match self.phase {
            Phase::RestartDue { at, .. } => Some(at),
            Phase::Healthy | Phase::Recovering(_) => None,
        }
    }

    /// Sync has failed until it catches up again, however it was restarted:
    /// a manual retry while offline keeps the failures seen so far, so the
    /// recovery is still announced once it catches up.
    fn on_restart(&mut self) {
        self.phase = match std::mem::replace(&mut self.phase, Phase::Healthy) {
            Phase::RestartDue { failures, .. } => Phase::Recovering(failures),
            phase @ (Phase::Healthy | Phase::Recovering(_)) => phase,
        };
    }
}

/// What the supervisor drives: the SDK's sync service, or a stand-in in
/// tests.
trait DrivenService: Sync {
    fn states(&self) -> Subscriber<ServiceState>;
    fn room_list_states(&self) -> Subscriber<RoomListState>;
    fn start(&self) -> impl Future<Output = ()> + Send;
    fn stop(&self) -> impl Future<Output = ()> + Send;
}

impl DrivenService for SyncService {
    fn states(&self) -> Subscriber<ServiceState> {
        self.state()
    }

    fn room_list_states(&self) -> Subscriber<RoomListState> {
        self.room_list_service().state()
    }

    fn start(&self) -> impl Future<Output = ()> + Send {
        SyncService::start(self)
    }

    fn stop(&self) -> impl Future<Output = ()> + Send {
        SyncService::stop(self)
    }
}

/// Drives `service` until the session's tasks end, then stops it.
async fn run_sync_service(client: Arc<Client>, service: Arc<SyncService>, tasks: SessionTasks) {
    let prepared = tasks
        .token()
        .run_until_cancelled(prepare_sync(&client))
        .await;
    if prepared.is_none() {
        return;
    }
    drive_until_ended(
        &*service,
        tasks.token(),
        |generation, results| spawn_offline_probe(client.clone(), generation, results, &tasks),
        || on_recovered(&client, &tasks),
    )
    .await;
}

async fn prepare_sync(client: &Client) {
    client
        .encryption()
        .wait_for_e2ee_initialization_tasks()
        .await;
    wait_until_sliding_sync_supported(client).await;
}

/// Only waiting is cut short once `ended` is cancelled: dropping a start or
/// stop of the SDK midway can lose its supervisor task, which it takes out
/// before waiting for it to finish, and the final stop would then return
/// while that task still syncs the ended session.
async fn drive_until_ended(
    service: &impl DrivenService,
    ended: &CancellationToken,
    start_offline_probe: impl Fn(u64, ProbeResults),
    on_recovered: impl Fn(),
) {
    let mut service_states = service.states();
    let mut room_list_states = service.room_list_states();
    let (probe_sender, mut probe_results) = mpsc::unbounded_channel();
    service.start().await;
    // Marks the state as observed so `next()` below only yields changes.
    let mut supervisor = SupervisorState::new(service_states.next_now());

    loop {
        let report = supervisor.report(&room_list_states.get(), Instant::now());
        if report.recovered {
            on_recovered();
        }
        if let Some(status) = report.status {
            let idle = status.state == SyncState::Idle;
            set_sync_status(status);
            if idle {
                request_room_list_refresh();
            }
        }

        let restart_at = supervisor.restart_at();
        let sync_retry_now = SYNC_RETRY_NOW.current();
        let restart_due = async move {
            match restart_at {
                Some(at) => tokio::time::sleep_until(at).await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            biased;
            () = ended.cancelled() => break,
            () = sync_retry_now.notified() => restart(&mut supervisor, service).await,
            () = restart_due => restart(&mut supervisor, service).await,
            next = service_states.next() => {
                let Some(next) = next else { break };
                if let Some(generation) = supervisor.on_service_state(next, Instant::now()) {
                    start_offline_probe(generation, probe_sender.clone());
                }
            }
            next = room_list_states.next() => {
                if next.is_none() {
                    break;
                }
            }
            Some((generation, cause)) = probe_results.recv() => {
                supervisor.on_probe_result(generation, cause);
            }
        }
    }
    service.stop().await;
}

async fn restart(supervisor: &mut SupervisorState, service: &impl DrivenService) {
    supervisor.on_restart();
    service.start().await;
}

/// A recoverable send failure pauses the room's send queue; syncing again
/// after failures means the network is back, so resume queued messages, and
/// whatever else waits for the network (see [`subscribe_to_sync_recoveries`]).
fn on_recovered(client: &Arc<Client>, tasks: &SessionTasks) {
    SYNC_RECOVERIES
        .current()
        .send_modify(|recoveries| *recoveries += 1);
    let client = client.clone();
    tasks.spawn(async move {
        resume_all_send_queues(&client).await;
    });
    retry_failed_read_receipts(true);
}

#[cfg(test)]
mod tests {
    use super::{
        Cause, DrivenService, ErrorCode, MAX_OPENED_ROOMS, RESTART_MAX_DELAY, SYNC_RETRY_NOW,
        SubscribedRooms, SupervisorState, drive_until_ended, entered_offline, offline_cause,
        restart_delay, retry_sync_now, running_sync_service_for_tests, start_running_sync,
        start_sync_service, steady_sync_state, stop_running_sync, supports_sliding_sync,
    };
    use crate::{
        client::{
            rooms::left_elsewhere::LeftElsewhereChecks,
            session::tasks::SessionTasks,
            testing::homeserver::{ROOM_ID, Route, routed_client},
        },
        dto::{SyncState, SyncStatusData},
    };
    use eyeball::{SharedObservable, Subscriber};
    use futures_util::FutureExt;
    use matrix_sdk::ruma::{OwnedRoomId, RoomId, api::SupportedVersions, owned_room_id};
    use matrix_sdk_ui::{
        room_list_service::State as RoomListState,
        sync_service::{State, SyncService},
    };
    use serde_json::json;
    use std::{
        collections::{BTreeMap, BTreeSet},
        sync::{Arc, Mutex},
        time::Duration,
    };
    use tokio::{
        sync::{Notify, watch},
        task::{AbortHandle, JoinHandle},
        time::Instant,
    };

    fn room(n: usize) -> OwnedRoomId {
        match RoomId::parse(format!("!room{n}:localhost")) {
            Ok(room_id) => room_id,
            Err(error) => panic!("{error:?}"),
        }
    }

    #[test]
    fn opening_rooms_never_drops_a_pinned_room() {
        let mut rooms = SubscribedRooms::default();
        let pinned = owned_room_id!("!verifying:localhost");
        rooms.pinned.insert(pinned.clone());
        assert_eq!(
            rooms.take_changed_union(),
            Some(BTreeSet::from([pinned.clone()]))
        );
        for n in 0..=MAX_OPENED_ROOMS {
            rooms.open(&room(n));
        }
        let union = rooms.take_changed_union();
        let expected: BTreeSet<OwnedRoomId> =
            (1..=MAX_OPENED_ROOMS).map(room).chain([pinned]).collect();
        assert_eq!(union, Some(expected));
    }

    #[test]
    fn an_unchanged_union_is_not_submitted_again() {
        let mut rooms = SubscribedRooms::default();
        rooms.open(&room(1));
        rooms.open(&room(2));
        assert!(rooms.take_changed_union().is_some());
        rooms.open(&room(1));
        assert_eq!(rooms.take_changed_union(), None);
        rooms.pinned.insert(room(2));
        assert_eq!(rooms.take_changed_union(), None);
        rooms.pinned.clear();
        assert_eq!(rooms.take_changed_union(), None);
        rooms.pinned.insert(room(3));
        assert!(rooms.take_changed_union().is_some());
    }

    #[test]
    fn room_list_must_be_running_to_be_idle() {
        assert_eq!(
            steady_sync_state(&State::Running, &RoomListState::Running),
            Some(SyncState::Idle)
        );
        for room_list in [
            RoomListState::Init,
            RoomListState::SettingUp,
            RoomListState::Recovering,
        ] {
            assert_eq!(
                steady_sync_state(&State::Running, &room_list),
                Some(SyncState::Updating)
            );
        }
    }

    #[test]
    fn offline_is_connecting_and_stopped_states_need_a_restart() {
        assert_eq!(
            steady_sync_state(&State::Offline, &RoomListState::Running),
            Some(SyncState::Connecting)
        );
        assert_eq!(
            steady_sync_state(&State::Idle, &RoomListState::Running),
            None
        );
        assert_eq!(
            steady_sync_state(&State::Terminated, &RoomListState::Running),
            None
        );
    }

    #[test]
    fn sliding_sync_requires_the_msc4186_flag() {
        let versions = ["v1.12".to_owned()];
        let with_flag = BTreeMap::from([("org.matrix.simplified_msc3575".to_owned(), true)]);
        let disabled = BTreeMap::from([("org.matrix.simplified_msc3575".to_owned(), false)]);
        assert!(supports_sliding_sync(&SupportedVersions::from_parts(
            &versions, &with_flag
        )));
        assert!(!supports_sliding_sync(&SupportedVersions::from_parts(
            &versions, &disabled
        )));
        assert!(!supports_sliding_sync(&SupportedVersions::from_parts(
            &versions,
            &BTreeMap::new()
        )));
    }

    #[test]
    fn restart_delay_is_short_and_bounded() {
        assert_eq!(restart_delay(0), Duration::from_secs(1));
        assert_eq!(restart_delay(1), Duration::from_secs(2));
        assert_eq!(restart_delay(3), Duration::from_secs(8));
        assert_eq!(restart_delay(4), RESTART_MAX_DELAY);
        assert_eq!(restart_delay(40), RESTART_MAX_DELAY);
    }

    #[test]
    fn offline_cause_prefers_the_probe_and_explains_repeated_failures() {
        let probed = (ErrorCode::Network, "details".to_owned());
        assert_eq!(offline_cause(Some(&probed), 3), Some(probed.clone()));
        assert_eq!(offline_cause(None, 1), None);
        assert_eq!(
            offline_cause(None, 2).map(|(code, _)| code),
            Some(ErrorCode::SyncKeepsFailing)
        );
    }

    #[test]
    fn a_running_to_running_update_hides_an_offline_round_trip() {
        assert!(entered_offline(&State::Running, &State::Offline));
        assert!(entered_offline(&State::Running, &State::Running));
        assert!(!entered_offline(&State::Offline, &State::Offline));
        assert!(!entered_offline(&State::Offline, &State::Running));
        assert!(!entered_offline(&State::Idle, &State::Running));
    }

    fn unreachable_cause() -> Cause {
        (ErrorCode::Network, "details".to_owned())
    }

    fn shown_error(
        supervisor: &mut SupervisorState,
        room_list: &RoomListState,
    ) -> Option<ErrorCode> {
        match supervisor.report(room_list, Instant::now()).status {
            Some(SyncStatusData {
                state: SyncState::Connecting,
                error_code,
                ..
            }) => error_code,
            other => panic!("expected Connecting, got {other:?}"),
        }
    }

    #[test]
    fn a_late_probe_answer_does_not_bring_back_a_stale_cause() {
        let start = Instant::now();
        let mut supervisor = SupervisorState::new(State::Running);
        let Some(first_probe) = supervisor.on_service_state(State::Offline, start) else {
            panic!("going offline must probe the server");
        };
        assert_eq!(shown_error(&mut supervisor, &RoomListState::Running), None);
        supervisor.on_service_state(State::Running, start);
        let caught_up = supervisor.report(&RoomListState::Running, start);
        assert!(caught_up.recovered);

        supervisor.on_probe_result(first_probe, Some(unreachable_cause()));
        let second_probe =
            supervisor.on_service_state(State::Offline, start + Duration::from_secs(1));
        assert!(second_probe.is_some_and(|second| second != first_probe));
        assert_eq!(shown_error(&mut supervisor, &RoomListState::Running), None);
    }

    #[test]
    fn only_the_latest_probe_answer_counts() {
        let start = Instant::now();
        let mut supervisor = SupervisorState::new(State::Running);
        let Some(first_probe) = supervisor.on_service_state(State::Offline, start) else {
            panic!("going offline must probe the server");
        };
        supervisor.on_service_state(State::Running, start);
        let Some(second_probe) =
            supervisor.on_service_state(State::Offline, start + Duration::from_secs(6))
        else {
            panic!("a probe is due again");
        };
        supervisor.on_probe_result(second_probe, Some(unreachable_cause()));
        supervisor.on_probe_result(first_probe, None);
        assert_eq!(
            shown_error(&mut supervisor, &RoomListState::Recovering),
            Some(unreachable_cause().0)
        );
    }

    #[test]
    fn offline_round_trips_count_the_same_whether_seen_or_merged() {
        let now = Instant::now();
        let mut seen = SupervisorState::new(State::Running);
        for state in [
            State::Offline,
            State::Running,
            State::Offline,
            State::Running,
        ] {
            seen.on_service_state(state, now);
        }
        let mut merged = SupervisorState::new(State::Running);
        for state in [State::Running, State::Running] {
            merged.on_service_state(state, now);
        }
        for supervisor in [&mut seen, &mut merged] {
            assert_eq!(
                shown_error(supervisor, &RoomListState::Recovering),
                Some(ErrorCode::SyncKeepsFailing)
            );
        }
    }

    #[test]
    fn a_stopped_service_is_restarted_once_per_delay_and_backs_off() {
        let now = Instant::now();
        let mut supervisor = SupervisorState::new(State::Running);
        supervisor.on_service_state(State::Idle, now);
        let scheduled = supervisor.report(&RoomListState::Running, now);
        assert!(
            scheduled
                .status
                .is_some_and(|status| status.retry_at_millis.is_some())
        );
        assert_eq!(supervisor.restart_at(), Some(now + restart_delay(0)));
        assert_eq!(supervisor.report(&RoomListState::Running, now).status, None);

        supervisor.on_restart();
        assert_eq!(supervisor.restart_at(), None);
        supervisor.on_service_state(State::Running, now);
        supervisor.on_service_state(State::Idle, now);
        supervisor.report(&RoomListState::Running, now);
        assert_eq!(supervisor.restart_at(), Some(now + restart_delay(1)));

        supervisor.on_restart();
        supervisor.on_service_state(State::Running, now);
        assert!(supervisor.report(&RoomListState::Running, now).recovered);
        assert!(!supervisor.report(&RoomListState::Running, now).recovered);
    }

    #[test]
    fn a_retry_while_offline_keeps_the_failures_until_sync_catches_up() {
        let now = Instant::now();
        let mut supervisor = SupervisorState::new(State::Running);
        let Some(probe) = supervisor.on_service_state(State::Offline, now) else {
            panic!("going offline must probe the server");
        };
        supervisor.on_probe_result(probe, Some(unreachable_cause()));

        supervisor.on_restart();
        assert_eq!(
            shown_error(&mut supervisor, &RoomListState::Running),
            Some(unreachable_cause().0)
        );
        supervisor.on_service_state(State::Running, now);
        assert!(supervisor.report(&RoomListState::Running, now).recovered);
    }

    #[test]
    fn a_retry_while_already_running_still_announces_the_recovery() {
        let now = Instant::now();
        let mut supervisor = SupervisorState::new(State::Running);
        supervisor.on_service_state(State::Offline, now);
        supervisor.on_service_state(State::Running, now);
        let catching_up = supervisor.report(&RoomListState::Recovering, now);
        assert!(!catching_up.recovered);

        supervisor.on_restart();
        assert!(supervisor.report(&RoomListState::Running, now).recovered);
    }

    /// Mimics how the SDK restarts a service that is offline: it takes the
    /// running supervisor task out, waits for it to finish, and only then
    /// starts the next one. The supervisor tasks it starts finish once the
    /// gate opens.
    struct GatedService {
        state: SharedObservable<State>,
        room_list: SharedObservable<RoomListState>,
        supervisor: tokio::sync::Mutex<Option<JoinHandle<()>>>,
        started: Mutex<Vec<AbortHandle>>,
        gate: watch::Sender<bool>,
        restarting: Notify,
    }

    impl GatedService {
        fn new() -> Self {
            Self {
                state: SharedObservable::new(State::Idle),
                room_list: SharedObservable::new(RoomListState::Init),
                supervisor: tokio::sync::Mutex::new(None),
                started: Mutex::new(Vec::new()),
                gate: watch::Sender::new(false),
                restarting: Notify::new(),
            }
        }

        fn spawn_supervisor(&self) -> JoinHandle<()> {
            let mut gate = self.gate.subscribe();
            let task = tokio::spawn(async move {
                let _ = gate.wait_for(|open| *open).await;
            });
            self.started
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .push(task.abort_handle());
            task
        }

        fn every_supervisor_finished(&self) -> bool {
            self.started
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .iter()
                .all(AbortHandle::is_finished)
        }
    }

    impl DrivenService for GatedService {
        fn states(&self) -> Subscriber<State> {
            self.state.subscribe()
        }

        fn room_list_states(&self) -> Subscriber<RoomListState> {
            self.room_list.subscribe()
        }

        async fn start(&self) {
            let mut supervisor = self.supervisor.lock().await;
            match self.state.get() {
                State::Running => return,
                State::Offline => {
                    let previous = supervisor.take();
                    self.restarting.notify_one();
                    if let Some(previous) = previous {
                        let _ = previous.await;
                    }
                }
                State::Idle | State::Terminated | State::Error(_) => {}
            }
            *supervisor = Some(self.spawn_supervisor());
            self.state.set(State::Running);
        }

        async fn stop(&self) {
            let mut supervisor = self.supervisor.lock().await;
            if matches!(self.state.get(), State::Idle) {
                return;
            }
            if let Some(previous) = supervisor.take() {
                let _ = previous.await;
            }
            self.state.set(State::Idle);
        }
    }

    /// A sign-out while a retry restarts the offline service.
    #[tokio::test(start_paused = true)]
    async fn ending_mid_restart_waits_for_the_sdk_supervisor_it_took_out() {
        let service = Arc::new(GatedService::new());
        let tasks = SessionTasks::new();
        tasks.spawn_winding_down({
            let service = service.clone();
            let ended = tasks.token().clone();
            async move {
                drive_until_ended(&*service, &ended, |_, _| {}, || {}).await;
            }
        });
        let mut states = service.state.subscribe();
        while !matches!(states.next_now(), State::Running) {
            states.next().await;
        }
        service.state.set(State::Offline);
        retry_sync_now();
        service.restarting.notified().await;

        let ending = tokio::spawn({
            let service = service.clone();
            async move {
                tasks.end().await;
                service.every_supervisor_finished()
            }
        });
        // With the clock paused this returns only once every task is idle,
        // i.e. once the ending is either done or stuck on the gate.
        tokio::time::sleep(Duration::from_secs(1)).await;
        service.gate.send_replace(true);
        match ending.await {
            Ok(finished) => assert!(
                finished,
                "the session ended while the SDK's previous supervisor still ran"
            ),
            Err(error) => panic!("ending the session panicked: {error:?}"),
        }
        assert!(matches!(service.state.get(), State::Idle));
    }

    #[tokio::test]
    async fn a_retry_requested_while_the_supervisor_is_busy_is_kept() {
        retry_sync_now();
        assert!(SYNC_RETRY_NOW.current().notified().now_or_never().is_some());
    }

    /// A homeserver with sliding sync whose long-polls never answer, so that
    /// the sync service keeps running until it is stopped.
    async fn syncing_client() -> Arc<matrix_sdk::Client> {
        let (client, _) = routed_client(ROOM_ID, |line| {
            if line.contains("/_matrix/client/versions") {
                Some(Route::ok(json!({
                    "versions": ["v1.11"],
                    "unstable_features": { "org.matrix.simplified_msc3575": true },
                })))
            } else if line.contains("org.matrix.simplified_msc3575/sync") {
                Some(Route {
                    status: "200 OK",
                    body: json!({ "pos": "0" }).to_string(),
                    delay: Duration::from_secs(3600),
                })
            } else {
                None
            }
        })
        .await;
        Arc::new(client)
    }

    async fn wait_until_running(service: &SyncService) {
        let mut states = service.state();
        while !matches!(states.next_now(), State::Running) {
            if states.next().await.is_none() {
                panic!("the sync service is gone");
            }
        }
    }

    async fn running_service() -> Arc<SyncService> {
        let Some(service) = running_sync_service_for_tests() else {
            panic!("no sync service is running");
        };
        wait_until_running(&service).await;
        service
    }

    #[tokio::test]
    async fn stopping_ends_every_task_and_the_sync_service() {
        let client = syncing_client().await;
        let tasks = start_running_sync(&crate::client::session::registry::current()).await;
        if let Err(error) = start_sync_service(
            client.clone(),
            LeftElsewhereChecks::spawn(client, &tasks),
            &tasks,
        )
        .await
        {
            panic!("starting sync failed: {error}");
        }
        let service = running_service().await;
        assert!(tasks.running_tasks() > 0);

        stop_running_sync(&crate::client::session::registry::current()).await;
        assert_eq!(tasks.running_tasks(), 0);
        assert!(matches!(service.state().get(), State::Idle));
        assert!(running_sync_service_for_tests().is_none());
    }

    #[tokio::test]
    async fn the_next_session_starts_only_once_the_previous_supervisor_is_gone() {
        let client = syncing_client().await;
        let previous = start_running_sync(&crate::client::session::registry::current()).await;
        if let Err(error) = start_sync_service(
            client.clone(),
            LeftElsewhereChecks::spawn(client.clone(), &previous),
            &previous,
        )
        .await
        {
            panic!("starting sync failed: {error}");
        }
        let previous_service = running_service().await;

        let next = start_running_sync(&crate::client::session::registry::current()).await;
        assert_eq!(previous.running_tasks(), 0);
        assert!(matches!(previous_service.state().get(), State::Idle));
        if let Err(error) = start_sync_service(
            client.clone(),
            LeftElsewhereChecks::spawn(client, &next),
            &next,
        )
        .await
        {
            panic!("starting sync failed: {error}");
        }
        running_service().await;
        assert!(matches!(previous_service.state().get(), State::Idle));
        stop_running_sync(&crate::client::session::registry::current()).await;
    }
}
