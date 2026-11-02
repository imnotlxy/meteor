//! Sliding sync lifecycle: runs the SDK's `SyncService`, maps its state onto
//! the coarse `SyncStatusData` shown in the room list header, and hooks
//! post-sync work (send queue recovery, read receipt retries, room list
//! refreshes, in-room verification replies) onto its state and room updates.
//!
//! `SyncService` runs in offline mode: after a failed request it polls
//! `/versions` and resumes as soon as the server answers, so a transient
//! timeout never turns into a long backoff.

use super::{
    describe_error,
    discovery::emit_own_membership_changes,
    read_receipt_retries::{forget_failed_read_receipts_of_left_rooms, retry_failed_read_receipts},
    room_members::forget_changed_members,
    room_profile::emit_room_details_changes,
    rooms::request_room_list_refresh,
    root_cause,
    send_queue::resume_all_send_queues,
    session::{check_issuing_session, current_session, issuing_session},
    session_tasks::SessionTasks,
    verification_sync::VerificationSync,
};
use crate::dto::{SyncState, SyncStatusData};
use crate::error::{ErrorCode, HubError, HubResult};
use crate::ffi::events;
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
use once_cell::sync::Lazy;
use std::{
    collections::{BTreeSet, VecDeque},
    sync::{Arc, Mutex, MutexGuard},
};
use tokio::{
    sync::{Notify, broadcast::error::RecvError, mpsc, watch},
    time::{Duration, Instant},
};
use tokio_util::sync::CancellationToken;

static RUNNING_SYNC: Mutex<Option<RunningSync>> = Mutex::new(None);
static SYNC_STATUS: Mutex<SyncStatusData> =
    Mutex::new(SyncStatusData::without_error(SyncState::Updating));
static SYNC_RETRY_NOW: Lazy<Notify> = Lazy::new(Notify::new);
/// Bumped whenever sync is up to date again after failing.
static SYNC_RECOVERIES: Lazy<watch::Sender<u64>> = Lazy::new(|| watch::channel(0).0);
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

fn running_sync() -> MutexGuard<'static, Option<RunningSync>> {
    RUNNING_SYNC
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn sync_handles() -> Option<SyncHandles> {
    running_sync().as_ref()?.service.clone()
}

/// The tasks of `session`, as long as it runs; `None` once it has ended, so
/// nothing can be spawned for an ended session into the next one's tasks.
pub(super) fn tasks_of_session(session: u64) -> Option<SessionTasks> {
    running_sync()
        .as_ref()
        .filter(|running| running.session == session)
        .map(|running| running.tasks.clone())
}

/// The tasks of the session the running command was issued in.
pub(super) fn command_tasks() -> HubResult<SessionTasks> {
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

pub(super) const SLIDING_SYNC_UNSUPPORTED: &str = "This homeserver does not support sliding sync \
     (MSC4186), which Meteor requires. Ask the server admin to enable it or use another server.";
const SYNC_KEEPS_FAILING: &str = "Sync keeps failing";
const SYNC_KEEPS_FAILING_DETAILS: &str =
    "The homeserver is reachable, but its sync requests keep failing.";
/// Entering offline mode this often without the room list catching up in
/// between means `/versions` answers while sync itself fails.
const REPEATED_OFFLINE_ENTRIES: u32 = 2;

fn set_sync_status(status: SyncStatusData) {
    let mut current = SYNC_STATUS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if *current == status {
        return;
    }
    *current = status.clone();
    drop(current);
    if status.state == SyncState::Connecting {
        super::typing::clear_typing_users();
    }
    events::sync_state(&status);
}

fn set_sync_state(state: SyncState) {
    set_sync_status(SyncStatusData::without_error(state));
}

pub fn current_sync_state() -> SyncStatusData {
    SYNC_STATUS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
}

pub(super) fn emit_current_sync_state() {
    events::sync_state(&current_sync_state());
}

/// Changes whenever sync is up to date again after failing, e.g. once the
/// network is back.
pub(super) fn subscribe_to_sync_recoveries() -> watch::Receiver<u64> {
    SYNC_RECOVERIES.subscribe()
}

#[cfg(test)]
pub(super) fn announce_sync_recovery_for_tests() {
    SYNC_RECOVERIES.send_modify(|recoveries| *recoveries += 1);
}

/// Leaves offline mode or skips a pending restart delay and syncs right away.
pub fn retry_sync_now() {
    SYNC_RETRY_NOW.notify_waiters();
}

fn unix_millis_after(delay: Duration) -> u64 {
    (std::time::SystemTime::now() + delay)
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since_epoch| {
            u64::try_from(since_epoch.as_millis()).unwrap_or(u64::MAX)
        })
}

pub(super) fn supports_sliding_sync(versions: &SupportedVersions) -> bool {
    SlidingSyncVersionBuilder::DiscoverNative
        .build(Some(versions))
        .is_ok()
}

/// Fails with a user-facing message when the server is reachable but lacks
/// native sliding sync, so login stops before a session is created.
pub(super) async fn ensure_sliding_sync_supported(client: &Client) -> HubResult<()> {
    let versions = client
        .supported_versions()
        .await
        .map_err(|error| HubError::sdk("Failed to query server versions", &error))?;
    if supports_sliding_sync(&versions) {
        Ok(())
    } else {
        Err(HubError::new(
            ErrorCode::Unsupported,
            SLIDING_SYNC_UNSUPPORTED,
        ))
    }
}

/// Ends whatever still runs for the previous session, then tracks the tasks
/// of `session`, the next one, which start sync with [`start_sync_service`].
pub(super) async fn start_running_sync(session: u64) -> SessionTasks {
    stop_running_sync().await;
    let tasks = SessionTasks::new();
    *running_sync() = Some(RunningSync {
        session,
        tasks: tasks.clone(),
        service: None,
    });
    tasks
}

/// The only way the session's sync and tasks end: returns once all of them
/// have finished, so none can restart the sync service or act on the ended
/// session afterwards.
pub(super) async fn stop_running_sync() {
    let running = running_sync().take();
    if let Some(running) = running {
        running.tasks.end().await;
    }
}

/// Starts syncing as one of `tasks`, the ones [`start_running_sync`] returned.
pub(super) async fn start_sync_service(
    client: Arc<Client>,
    tasks: &SessionTasks,
) -> Result<(), String> {
    set_sync_state(SyncState::Updating);

    let service = SyncService::builder((*client).clone())
        .with_offline_mode()
        .build()
        .await
        .map(Arc::new)
        .map_err(|error| describe_error(&error))?;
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

    spawn_room_update_listener(&client, verification, tasks);
    tasks.spawn_winding_down(run_sync_service(client, service, tasks.token().clone()));
    Ok(())
}

#[cfg(test)]
pub(super) fn running_sync_service_for_tests() -> Option<Arc<SyncService>> {
    Some(sync_handles()?.subscriptions.service.clone())
}

/// The running session's verification bookkeeping, as seen by the session the
/// running command was issued in.
pub(super) async fn current_verification_sync() -> Option<Arc<VerificationSync>> {
    let verification = sync_handles()?.verification;
    check_issuing_session().ok()?;
    Some(verification)
}

/// Gives an opened room the full room subscription (more timeline events and
/// extra state such as pinned events) instead of the room list's one event.
pub(super) async fn subscribe_to_room(room_id: &RoomId) {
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
pub(super) struct RoomSubscriptions {
    service: Arc<SyncService>,
    /// Held while submitting so that submissions reach the SDK in the order
    /// their changes were made.
    rooms: tokio::sync::Mutex<SubscribedRooms>,
}

impl RoomSubscriptions {
    pub(super) fn new(service: Arc<SyncService>) -> Self {
        Self {
            service,
            rooms: tokio::sync::Mutex::new(SubscribedRooms::default()),
        }
    }

    pub(super) async fn open(&self, room_id: &RoomId) {
        self.change(|rooms| rooms.open(room_id)).await;
    }

    /// Keeps the rooms `pinned` returns subscribed, however many rooms are
    /// opened meanwhile. `pinned` is called while the subscriptions are
    /// locked.
    pub(super) async fn set_pinned(&self, pinned: impl FnOnce() -> BTreeSet<OwnedRoomId>) {
        self.change(|rooms| rooms.pinned = pinned()).await;
    }

    #[cfg(test)]
    pub(super) async fn pinned_for_tests(&self) -> BTreeSet<OwnedRoomId> {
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
                    emit_own_membership_changes(&client, &updates);
                    forget_failed_read_receipts_of_left_rooms(
                        updates.left.keys().map(AsRef::as_ref),
                    );
                    request_room_list_refresh();
                    retry_failed_read_receipts(false);
                }
                Err(RecvError::Lagged(_)) => {
                    verification.on_missed_room_updates();
                    request_room_list_refresh();
                    retry_failed_read_receipts(false);
                }
                Err(RecvError::Closed) => break,
            }
        }
    });
}

/// Restored sessions skip the login-time check, so a server that dropped
/// sliding sync is reported here instead of silently never syncing. Returns
/// `false` when cancelled.
async fn wait_until_sliding_sync_supported(client: &Client, cancel: &CancellationToken) -> bool {
    loop {
        // Unreachable servers are handled by offline mode once syncing.
        let Ok(versions) = client.supported_versions().await else {
            return true;
        };
        if supports_sliding_sync(&versions) {
            return true;
        }
        set_sync_status(SyncStatusData {
            state: SyncState::Connecting,
            error: Some(SLIDING_SYNC_UNSUPPORTED.to_owned()),
            error_details: Some(SLIDING_SYNC_UNSUPPORTED.to_owned()),
            retry_at_millis: None,
            persistent: true,
        });
        tokio::select! {
            _ = cancel.cancelled() => return false,
            _ = SYNC_RETRY_NOW.notified() => {}
        }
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

/// Why sync is offline: the probed cause if the server is unreachable,
/// otherwise a generic note once sync has failed repeatedly against a server
/// that still answers `/versions`.
fn offline_cause(
    probed: Option<&(String, String)>,
    offline_entries: u32,
) -> Option<(String, String)> {
    probed.cloned().or_else(|| {
        (offline_entries >= REPEATED_OFFLINE_ENTRIES).then(|| {
            (
                SYNC_KEEPS_FAILING.to_owned(),
                SYNC_KEEPS_FAILING_DETAILS.to_owned(),
            )
        })
    })
}

type ProbeResult = Option<(String, String)>;

/// The SDK drops the sync error when it enters offline mode, so ask the
/// server ourselves to tell the user why it is unreachable. Sends `None` when
/// the server answers.
fn spawn_offline_probe(client: Arc<Client>, results: mpsc::UnboundedSender<ProbeResult>) {
    tokio::spawn(async move {
        let config = RequestConfig::new()
            .disable_retry()
            .timeout(OFFLINE_PROBE_TIMEOUT);
        let cause = client
            .fetch_server_versions(Some(config))
            .await
            .err()
            .map(|error| {
                let summary = error
                    .as_client_api_error()
                    .map_or_else(|| root_cause(&error), ToString::to_string);
                (summary, describe_error(&error))
            });
        let _ = results.send(cause);
    });
}

/// `Subscriber::next` only yields the latest state, so a quick
/// Running → Offline → Running round trip shows up as Running → Running.
fn entered_offline(previous: &ServiceState, next: &ServiceState) -> bool {
    match next {
        ServiceState::Offline => !matches!(previous, ServiceState::Offline),
        ServiceState::Running => matches!(previous, ServiceState::Running),
        ServiceState::Idle | ServiceState::Terminated | ServiceState::Error(_) => false,
    }
}

struct SyncSupervisor {
    client: Arc<Client>,
    service: Arc<SyncService>,
    /// Set after any failure; cleared once the room list is up to date again.
    recovering: bool,
    restart_attempt: u32,
    restart_at: Option<Instant>,
    offline_error: Option<(String, String)>,
    /// Offline mode entries since the room list was last up to date.
    offline_entries: u32,
    last_probe_at: Option<Instant>,
}

impl SyncSupervisor {
    fn report(&mut self, service_state: &ServiceState, room_list_state: &RoomListState) {
        match steady_sync_state(service_state, room_list_state) {
            Some(SyncState::Idle) => {
                self.restart_attempt = 0;
                self.offline_error = None;
                self.offline_entries = 0;
                if self.recovering {
                    self.recovering = false;
                    self.on_recovered();
                }
                set_sync_state(SyncState::Idle);
                request_room_list_refresh();
            }
            // Leaving offline mode only to fail again would otherwise flip
            // the header between Updating and Connecting without a cause.
            Some(SyncState::Connecting | SyncState::Updating)
                if self.offline_entries >= REPEATED_OFFLINE_ENTRIES
                    || matches!(service_state, ServiceState::Offline) =>
            {
                self.recovering = true;
                let (error, error_details) =
                    offline_cause(self.offline_error.as_ref(), self.offline_entries).unzip();
                set_sync_status(SyncStatusData {
                    state: SyncState::Connecting,
                    error,
                    error_details,
                    retry_at_millis: None,
                    persistent: false,
                });
            }
            Some(state) => set_sync_state(state),
            None => self.schedule_restart(service_state),
        }
    }

    /// A recoverable send failure pauses the room's send queue; syncing again
    /// after failures means the network is back, so resume queued messages,
    /// and whatever else waits for the network (see
    /// [`subscribe_to_sync_recoveries`]).
    fn on_recovered(&self) {
        SYNC_RECOVERIES.send_modify(|recoveries| *recoveries += 1);
        let client = self.client.clone();
        tokio::spawn(async move {
            resume_all_send_queues(&client).await;
        });
        retry_failed_read_receipts(true);
    }

    fn schedule_restart(&mut self, service_state: &ServiceState) {
        self.recovering = true;
        if self.restart_at.is_some() {
            return;
        }
        let delay = restart_delay(self.restart_attempt);
        self.restart_attempt = self.restart_attempt.saturating_add(1);
        self.restart_at = Some(Instant::now() + delay);
        let (error, error_details) = match service_state {
            ServiceState::Error(error) => (
                Some(root_cause(error.as_ref())),
                Some(describe_error(error.as_ref())),
            ),
            _ => (None, None),
        };
        set_sync_status(SyncStatusData {
            state: SyncState::Connecting,
            error,
            error_details,
            retry_at_millis: Some(unix_millis_after(delay)),
            persistent: false,
        });
    }

    fn on_offline(&mut self, probe_results: &mpsc::UnboundedSender<ProbeResult>) {
        self.offline_entries = self.offline_entries.saturating_add(1);
        if self
            .last_probe_at
            .is_some_and(|at| at.elapsed() < OFFLINE_PROBE_INTERVAL)
        {
            return;
        }
        self.last_probe_at = Some(Instant::now());
        spawn_offline_probe(self.client.clone(), probe_results.clone());
    }

    async fn restart(&mut self) {
        self.restart_at = None;
        self.service.start().await;
    }
}

async fn run_sync_service(
    client: Arc<Client>,
    service: Arc<SyncService>,
    cancel: CancellationToken,
) {
    let encryption = client.encryption();
    tokio::select! {
        _ = cancel.cancelled() => return,
        _ = encryption.wait_for_e2ee_initialization_tasks() => {}
    }
    if !wait_until_sliding_sync_supported(&client, &cancel).await {
        return;
    }

    let mut service_states = service.state();
    let mut room_list_states = service.room_list_service().state();
    let (probe_sender, mut probe_results) = mpsc::unbounded_channel();
    let mut supervisor = SyncSupervisor {
        client,
        service: service.clone(),
        recovering: false,
        restart_attempt: 0,
        restart_at: None,
        offline_error: None,
        offline_entries: 0,
        last_probe_at: None,
    };
    service.start().await;

    loop {
        // Marks the state as observed so `next()` below only yields changes.
        let service_state = service_states.next_now();
        supervisor.report(&service_state, &room_list_states.get());

        let restart_at = supervisor.restart_at;
        let restart_due = async move {
            match restart_at {
                Some(at) => tokio::time::sleep_until(at).await,
                None => std::future::pending().await,
            }
        };
        tokio::select! {
            _ = cancel.cancelled() => break,
            _ = SYNC_RETRY_NOW.notified() => supervisor.restart().await,
            () = restart_due => supervisor.restart().await,
            next = service_states.next() => {
                let Some(next) = next else { break };
                if entered_offline(&service_state, &next) {
                    supervisor.on_offline(&probe_sender);
                }
            }
            next = room_list_states.next() => {
                if next.is_none() {
                    break;
                }
            }
            Some(cause) = probe_results.recv() => supervisor.offline_error = cause,
        }
    }
    service.stop().await;
}

#[cfg(test)]
mod tests {
    use super::{
        MAX_OPENED_ROOMS, RESTART_MAX_DELAY, SYNC_KEEPS_FAILING, SubscribedRooms, entered_offline,
        offline_cause, restart_delay, running_sync_service_for_tests, start_running_sync,
        start_sync_service, steady_sync_state, stop_running_sync, supports_sliding_sync,
    };
    use crate::{
        client::{
            session::current_session,
            test_homeserver::{ROOM_ID, Route, routed_client},
        },
        dto::SyncState,
    };
    use matrix_sdk::ruma::{OwnedRoomId, RoomId, api::SupportedVersions, owned_room_id};
    use matrix_sdk_ui::{
        room_list_service::State as RoomListState,
        sync_service::{State, SyncService},
    };
    use serde_json::json;
    use std::{
        collections::{BTreeMap, BTreeSet},
        sync::Arc,
        time::Duration,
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
        let probed = ("Connection refused".to_owned(), "details".to_owned());
        assert_eq!(offline_cause(Some(&probed), 3), Some(probed.clone()));
        assert_eq!(offline_cause(None, 1), None);
        assert_eq!(
            offline_cause(None, 2).map(|(summary, _)| summary),
            Some(SYNC_KEEPS_FAILING.to_owned())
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
        let tasks = start_running_sync(current_session()).await;
        if let Err(error) = start_sync_service(client, &tasks).await {
            panic!("starting sync failed: {error}");
        }
        let service = running_service().await;
        assert!(tasks.running_tasks() > 0);

        stop_running_sync().await;
        assert_eq!(tasks.running_tasks(), 0);
        assert!(matches!(service.state().get(), State::Idle));
        assert!(running_sync_service_for_tests().is_none());
    }

    #[tokio::test]
    async fn the_next_session_starts_only_once_the_previous_supervisor_is_gone() {
        let client = syncing_client().await;
        let previous = start_running_sync(current_session()).await;
        if let Err(error) = start_sync_service(client.clone(), &previous).await {
            panic!("starting sync failed: {error}");
        }
        let previous_service = running_service().await;

        let next = start_running_sync(current_session()).await;
        assert_eq!(previous.running_tasks(), 0);
        assert!(matches!(previous_service.state().get(), State::Idle));
        if let Err(error) = start_sync_service(client, &next).await {
            panic!("starting sync failed: {error}");
        }
        running_service().await;
        assert!(matches!(previous_service.state().get(), State::Idle));
        stop_running_sync().await;
    }
}
