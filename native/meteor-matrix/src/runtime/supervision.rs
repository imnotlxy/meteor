//! Keeps an account connected: runs the pair of sync connections and starts
//! a new pair when one goes down, for as long as the account runs. Sync never
//! stops by itself short of the session being over, however it fails: every
//! wait here is short, or what the server asked for, and ends early when the
//! user says to try now.

use super::{
    OnSessionOver, Session, members, multi, room_changes,
    room_changes::RoomChanges,
    room_list,
    rooms_sync::{self, RoomSubscriptions, SubscriptionRequest},
    server::ServerApi,
    status::{Cause, Link, Report, SyncHealth},
};
use crate::accounts::{Account, AccountEvent};
use crate::crypto::{
    CatchUp, CryptoError, E2eeChanges, E2eeHost, E2eeSync, KeyRequest, OutgoingRequests, SyncEnd,
    earliest_of,
};
use crate::ops::{keep_own_presence_alive, push_presence_changes, retry_read_receipts};
use crate::rooms::{
    BackfillSink, Backfills, FoundInHistory, LeftElsewhereChecks, mark_rooms_left_elsewhere,
};
use crate::send::{self, RoomMessages};
use crate::timelines;
use matrix_sdk_crypto::types::SecretsBundle;
use meteor_dto::{ErrorCode, SyncState, UserIdentitiesChangedData};
use meteor_net::{Net, NetError, SendOptions, SessionEvent, describe_error};
use meteor_sync::{Backoff, Connection, Generation};
use ruma::{OwnedRoomId, RoomId, api::client::uiaa::AuthData};
use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex, PoisonError},
    time::{Duration, SystemTime},
};
use tokio::sync::{Mutex as AsyncMutex, broadcast, mpsc, watch};

const RESTART_BASE_DELAY: Duration = Duration::from_secs(1);
const RESTART_MAX_DELAY: Duration = Duration::from_secs(10);
const PROBE_BASE_DELAY: Duration = Duration::from_secs(1);
const PROBE_MAX_DELAY: Duration = Duration::from_secs(10);
/// How long the server gets to answer a look at it, which says nothing about
/// sync: the next look comes right after.
const PROBE_TIMEOUT: Duration = Duration::from_secs(10);

/// How an account's sync is told what to do, and tells how it is doing.
pub struct SyncControl {
    health: Mutex<SyncHealth>,
    retry_now: watch::Sender<u64>,
    /// Moves on when the room list is up to date again.
    caught_up: watch::Sender<u64>,
    /// Moves on when previews may have lost what they showed.
    history_gaps: watch::Sender<u64>,
    /// Moves on when that follows a failure.
    recoveries: watch::Sender<u64>,
    /// Moves on with every sign of life from the server.
    reachable: watch::Sender<u64>,
    states: watch::Sender<SyncState>,
    /// Moves on whenever `states` turns to connecting.
    losses: watch::Sender<u64>,
    /// Whether what the rooms connection last committed reached the end of
    /// the room list, and has been handed on to those who work on it.
    whole_list: watch::Sender<bool>,
    /// Whether the connections are to run. Only `meteor-headless` ever has
    /// them not.
    wanted: watch::Sender<bool>,
    /// Whether they do. A stop is over when this says so.
    connected: watch::Sender<bool>,
    /// Encryption had its first go at setting up, however that ended.
    set_up_tried: watch::Sender<bool>,
    /// Keeps the connections from looking at the server at the same time.
    probing: AsyncMutex<()>,
    subscriptions: mpsc::UnboundedSender<SubscriptionRequest>,
    subscription_requests: Mutex<Option<mpsc::UnboundedReceiver<SubscriptionRequest>>>,
}

impl Default for SyncControl {
    fn default() -> Self {
        let (subscriptions, requests) = mpsc::unbounded_channel();
        Self {
            health: Mutex::default(),
            retry_now: watch::Sender::new(0),
            caught_up: watch::Sender::new(0),
            history_gaps: watch::Sender::new(0),
            recoveries: watch::Sender::new(0),
            reachable: watch::Sender::new(0),
            states: watch::Sender::new(SyncState::Updating),
            losses: watch::Sender::new(0),
            whole_list: watch::Sender::new(false),
            wanted: watch::Sender::new(true),
            connected: watch::Sender::new(false),
            set_up_tried: watch::Sender::new(false),
            probing: AsyncMutex::new(()),
            subscriptions,
            subscription_requests: Mutex::new(Some(requests)),
        }
    }
}

impl SyncControl {
    /// Ends every wait of sync that is ours to end.
    pub fn retry_now(&self) {
        self.retry_now.send_modify(|requests| *requests += 1);
    }

    /// Keeps the connections of an account about to start from starting.
    pub(super) fn hold_back(&self) {
        self.wanted.send_replace(false);
    }

    /// Connects, for an account that isn't.
    pub fn start_syncing(&self) {
        self.wanted.send_replace(true);
    }

    /// Returns once nothing is connected any more. What the connections had
    /// is stored, and the next start goes on from there.
    pub async fn stop_syncing(&self) {
        self.wanted.send_replace(false);
        let mut connected = self.connected.subscribe();
        // The sender is `self`.
        let _ = connected.wait_for(|connected| !*connected).await;
    }

    #[cfg(test)]
    pub(crate) fn is_connected(&self) -> bool {
        *self.connected.borrow()
    }

    #[cfg(test)]
    pub(crate) async fn until_connected(&self) {
        let mut connected = self.connected.subscribe();
        // The sender is `self`.
        let _ = connected.wait_for(|connected| *connected).await;
    }

    /// Returns once this device's keys had their chance to reach the server,
    /// which needs no sync: others can find the device from then on.
    pub async fn encryption_set_up_tried(&self) {
        let mut tried = self.set_up_tried.subscribe();
        // The sender is `self`.
        let _ = tried.wait_for(|tried| *tried).await;
    }

    /// Returns once every room the server lists is stored, the server holds
    /// no to-device messages for this device, and the timelines have dealt
    /// with both: what the list shows is as readable as the keys make it.
    /// [`SyncState::Idle`] is not that, as it comes with the first hundred
    /// rooms. A list that turned out longer meanwhile starts this over.
    pub(crate) async fn until_caught_up(&self, crypto: &CatchUp, timelines: &timelines::Timelines) {
        let mut whole_list = self.whole_list.subscribe();
        loop {
            // The sender is `self`.
            let _ = whole_list.wait_for(|whole| *whole).await;
            crypto.drained().await;
            timelines.settled().await;
            if self.has_whole_list() {
                return;
            }
        }
    }

    /// As of the last answer the rooms connection committed, which a stop
    /// leaves standing.
    pub(crate) fn has_whole_list(&self) -> bool {
        *self.whole_list.borrow()
    }

    #[cfg(test)]
    pub(crate) async fn until_whole_list(&self) {
        let mut whole_list = self.whole_list.subscribe();
        let _ = whole_list.wait_for(|whole| *whole).await;
    }

    #[cfg(test)]
    pub(crate) async fn until_list_not_whole(&self) {
        let mut whole_list = self.whole_list.subscribe();
        let _ = whole_list.wait_for(|whole| !*whole).await;
    }

    pub(super) fn note_whole_list(&self, whole: bool) {
        self.whole_list.send_if_modified(|known| {
            let changed = *known != whole;
            *known = whole;
            changed
        });
    }

    /// Looks at the server until it answers, whoever else is waiting for that:
    /// one look goes for all of them. `on_probed` hears each look's outcome.
    pub(crate) async fn until_reachable(&self, net: &Net, on_probed: impl Fn(Option<Cause>)) {
        let mut attempt = 0;
        loop {
            let seen = *self.reachable.borrow();
            let probing = self.probing.lock().await;
            if *self.reachable.borrow() != seen {
                return;
            }
            let answered = net.probe(PROBE_TIMEOUT).await;
            let found = answered.as_ref().err().map(cause_of);
            drop(probing);
            let is_up = found.is_none();
            on_probed(found);
            if is_up {
                self.reachable.send_modify(|count| *count += 1);
                return;
            }
            let mut retry_now = self.retry_now.subscribe();
            let wait = probe_backoff(attempt);
            until_told_otherwise(&mut retry_now, wait).await;
            attempt += 1;
        }
    }

    /// A room's timeline got a gap: sync may keep going without another
    /// sign that one is there, as a room can come long after catching up.
    pub(crate) fn note_history_gap(&self) {
        self.history_gaps.send_modify(|count| *count += 1);
    }

    /// Changes whenever the room list is up to date again, the first time
    /// included.
    pub(crate) fn subscribe_to_caught_up(&self) -> watch::Receiver<u64> {
        self.caught_up.subscribe()
    }

    /// Changes with every sign of life from the server.
    pub(crate) fn subscribe_to_reachable(&self) -> watch::Receiver<u64> {
        self.reachable.subscribe()
    }

    /// Changes whenever sync is up to date again after failing, e.g. once the
    /// network is back.
    pub fn subscribe_to_recoveries(&self) -> watch::Receiver<u64> {
        self.recoveries.subscribe()
    }

    /// Tells whether it is worth asking the server for what can wait.
    pub fn subscribe_to_states(&self) -> watch::Receiver<SyncState> {
        self.states.subscribe()
    }

    /// Changes whenever sync loses the server.
    pub(crate) fn subscribe_to_losses(&self) -> watch::Receiver<u64> {
        self.losses.subscribe()
    }

    /// Gives the room the full subscription of an opened room.
    pub fn open_room(&self, room_id: &RoomId) {
        let _ = self
            .subscriptions
            .send(SubscriptionRequest::Open(room_id.to_owned()));
    }

    /// Keeps `rooms` subscribed, however many others are opened meanwhile.
    pub fn set_pinned_rooms(&self, rooms: BTreeSet<OwnedRoomId>) {
        let _ = self.subscriptions.send(SubscriptionRequest::Pin(rooms));
    }

    fn take_subscription_requests(&self) -> Option<mpsc::UnboundedReceiver<SubscriptionRequest>> {
        self.subscription_requests
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
    }

    fn change_health(&self, account: &Account, change: impl FnOnce(&mut SyncHealth) -> Report) {
        let report = {
            let mut health = self.health.lock().unwrap_or_else(PoisonError::into_inner);
            change(&mut health)
        };
        let lost = self.states.send_if_modified(|state| {
            let changed = *state != report.status.state;
            *state = report.status.state;
            changed
        }) && report.status.state == SyncState::Connecting;
        // After the state, so that whoever saw no loss counted yet still
        // finds the state it left.
        if lost {
            self.losses.send_modify(|count| *count += 1);
        }
        if account.sync_state().as_ref() != Some(&report.status) {
            account.publish_sync_state(report.status);
        }
        if report.caught_up {
            self.caught_up.send_modify(|count| *count += 1);
        }
        if report.recovered {
            self.recoveries.send_modify(|count| *count += 1);
        }
    }
}

/// What the tasks of a running account share.
pub(super) struct Running {
    pub(super) account: Arc<Account>,
    pub(super) session: Arc<Session>,
    pub(super) left_elsewhere: LeftElsewhereChecks,
    pub(super) room_changes: RoomChanges,
    on_session_over: OnSessionOver,
}

impl Running {
    fn new(
        account: &Arc<Account>,
        session: Arc<Session>,
        room_changes: RoomChanges,
        on_session_over: OnSessionOver,
    ) -> Self {
        let left_elsewhere = LeftElsewhereChecks::spawn(account.tasks(), {
            let rooms = session.rooms.clone();
            let server = ServerApi(session.net.clone());
            move || {
                let (rooms, server) = (rooms.clone(), server.clone());
                async move { mark_rooms_left_elsewhere(&rooms, &server).await }
            }
        });
        Self {
            account: account.clone(),
            session,
            left_elsewhere,
            room_changes,
            on_session_over,
        }
    }

    pub(super) fn control(&self) -> &SyncControl {
        &self.session.sync
    }

    pub(super) fn report(&self, change: impl FnOnce(&mut SyncHealth) -> Report) {
        self.control().change_health(&self.account, change);
    }

    /// Waits out a failure as `backoff` says, showing that sync is not getting
    /// through meanwhile. What the server demands can't be cut short; only
    /// the end of the account does that, which drops this.
    pub(super) async fn wait_out(&self, link: Link, connection: &Connection, backoff: Backoff) {
        let now = SystemTime::now();
        let earliest = earliest_of(backoff, now);
        let wait = backoff.delay.max(earliest);
        let keeps_failing = connection.keeps_failing();
        self.report(|health| health.on_waiting(link, now + wait, keeps_failing));
        let mut retry_now = self.control().retry_now.subscribe();
        wait_past(&mut retry_now, earliest, wait).await;
    }

    /// Returns once the server answers again, telling meanwhile why it does
    /// not. Only the answer ends this, or the end of the account.
    pub(super) async fn until_reachable(&self, link: Link, connection: &Connection) {
        let keeps_failing = connection.keeps_failing();
        self.report(|health| health.on_offline(link, keeps_failing));
        self.control()
            .until_reachable(&self.session.net, |found| {
                self.report(|health| health.on_probed(found));
            })
            .await;
    }

    pub(super) fn resuming(&self, link: Link, connection: &Connection) {
        let keeps_failing = connection.keeps_failing();
        self.report(|health| health.on_resuming(link, keeps_failing));
    }

    pub(super) fn progressed(&self, link: Link, rooms_running: bool) {
        self.report(|health| health.on_progress(link, rooms_running));
        self.control().reachable.send_modify(|count| *count += 1);
    }
}

/// `earliest` is what the server demands, which nobody can cut short.
async fn wait_past(retry_now: &mut watch::Receiver<u64>, earliest: Duration, wait: Duration) {
    tokio::time::sleep(earliest).await;
    until_told_otherwise(retry_now, wait.saturating_sub(earliest)).await;
}

/// Also ends at once for a request made since `retry_now` last looked.
async fn until_told_otherwise(retry_now: &mut watch::Receiver<u64>, wait: Duration) {
    tokio::select! {
        () = tokio::time::sleep(wait) => {}
        _ = retry_now.changed() => {}
    }
}

fn cause_of(error: &NetError) -> Cause {
    (error.code(), describe_error(error))
}

/// How long to leave the server alone after `attempt` looks at it failed.
pub(crate) fn probe_backoff(attempt: u32) -> Duration {
    exponential(attempt, PROBE_BASE_DELAY, PROBE_MAX_DELAY)
}

fn exponential(attempt: u32, base: Duration, longest: Duration) -> Duration {
    base.saturating_mul(1u32.checked_shl(attempt).unwrap_or(u32::MAX))
        .min(longest)
}

/// Starts everything of `account` as its tasks. Takes no time and needs no
/// network: nothing here may hold up whoever is starting the account.
pub(super) fn start(account: &Arc<Account>, session: Arc<Session>, on_session_over: OnSessionOver) {
    let tasks = account.tasks();
    let (room_changes, synced_changes) = RoomChanges::channel();
    let running = Arc::new(Running::new(
        account,
        session,
        room_changes,
        on_session_over,
    ));
    running.report(|health| health.on_unsupported(false));
    tasks.spawn(room_list::forward_room_list(
        account.clone(),
        running.session.rooms.clone(),
    ));
    tasks.spawn(room_changes::follow_rooms(
        account.clone(),
        running.session.clone(),
        synced_changes,
    ));
    tasks.spawn(multi::follow_unread(
        account.clone(),
        running.session.rooms.clone(),
    ));
    tasks.spawn(retry_read_receipts(
        account.clone(),
        running.session.clone(),
    ));
    tasks.spawn(watch_session(running.clone()));
    tasks.spawn(follow_settings(running.clone()));
    tasks.spawn(settle_previews(running.clone()));
    tasks.spawn(bridge_old_history(running.clone()));
    tasks.spawn(timelines::run(running.session.timelines.clone()));
    let (search, sync) = (running.session.search.clone(), running.session.sync.clone());
    let security = running.session.security.clone();
    tasks.spawn(async move { search.run(sync, security).await });
    tasks.spawn(run_crypto(running.clone()));
    tasks.spawn(running.session.rtc.sticky.clone().run());
    tasks.spawn(crate::ops::follow_calls(
        account.clone(),
        running.session.clone(),
    ));
    tasks.spawn(crate::ops::follow_call_log(
        account.clone(),
        running.session.clone(),
    ));
    tasks.spawn(crate::ops::follow_new_devices(running.session.clone()));
    tasks.spawn(crate::ops::keep_own_profile(
        account.clone(),
        running.session.clone(),
        running.control().subscribe_to_caught_up(),
        running.session.account.own_profile.subscribe_to_changes(),
        crate::ops::SyncWatch {
            states: running.control().subscribe_to_states(),
            losses: running.control().subscribe_to_losses(),
        },
    ));
    tasks.spawn(send::follow_uploads(RoomMessages::new(
        running.session.clone(),
    )));
    tasks.spawn(crate::notify::keep_taking_in_actions(
        account.clone(),
        running.session.clone(),
    ));
    tasks.spawn(crate::notify::keep_asking_for_wanted_keys(
        account.clone(),
        running.session.clone(),
    ));
    tasks.spawn(send::run(
        RoomMessages::new(running.session.clone()),
        running.left_elsewhere.clone(),
    ));
    tasks.spawn(push_presence_changes(
        account.clone(),
        running.session.clone(),
    ));
    tasks.spawn(keep_own_presence_alive(
        running.session.clone(),
        running.control().wanted.subscribe(),
    ));
    tasks.spawn(keep_connected(running));
}

/// Subscribed before the first request goes out, so that a token revoked
/// while the app was closed can't be reported before anyone listens.
async fn watch_session(running: Arc<Running>) {
    let mut events = running.session.net.session_events();
    loop {
        match events.recv().await {
            Ok(SessionEvent::Revoked) => {
                (running.on_session_over)(running.account.id().clone());
                return;
            }
            Ok(SessionEvent::TokensChanged) | Err(broadcast::error::RecvError::Lagged(_)) => {}
            Err(broadcast::error::RecvError::Closed) => return,
        }
    }
}

async fn follow_settings(running: Arc<Running>) {
    let mut hidden = running
        .account
        .settings()
        .subscribe_to_hide_unknown_events();
    while hidden.changed().await.is_ok() {
        let hide = *hidden.borrow_and_update();
        if let Err(error) = running.session.rooms.set_hide_unknown_msgtypes(hide).await {
            eprintln!("meteor: applying the unknown events setting failed: {error}");
        }
        running.session.timelines.rules_changed();
    }
}

/// What history turned up goes where it shows, a page at a time: a room that
/// has a message among its encrypted events is done by that, whatever other
/// rooms are still going through.
struct BackfilledToTimelines<'a>(&'a timelines::Timelines);

impl BackfillSink for BackfilledToTimelines<'_> {
    async fn take(&self, room_id: &RoomId, found: FoundInHistory) {
        if !found.redacted.is_empty() {
            self.0.show_redacted(room_id, found.redacted).await;
        }
        if !found.stored.is_empty() {
            self.0
                .decrypt_and_show(room_id, found.stored, KeyRequest::History)
                .await;
        }
    }
}

/// Goes over the previews stored events can't settle whenever a room comes up
/// with one, and whenever the room list has caught up, which is when rooms
/// that failed last time get their next chance.
async fn settle_previews(running: Arc<Running>) {
    let server = ServerApi(running.session.net.clone());
    let sink = BackfilledToTimelines(&running.session.timelines);
    let rooms = &running.session.rooms;
    let mut caught_up = running.control().caught_up.subscribe();
    let mut unsettled = rooms.subscribe_to_unsettled_previews();
    let mut backfills = Backfills::new(rooms, &server, &sink);
    loop {
        let moved_on = tokio::select! {
            moved_on = caught_up.changed() => moved_on,
            moved_on = unsettled.changed() => moved_on,
            () = backfills.next_finished(), if backfills.is_busy() => continue,
        };
        if moved_on.is_err() {
            return;
        }
        match rooms.rooms_needing_backfill().await {
            Ok(needing) => backfills.want(needing),
            Err(error) => eprintln!("meteor: finding previews to settle failed: {error}"),
        }
    }
}

/// Closes the gaps behind imported history as sync tells where it goes on,
/// what an earlier run left of them, and what a failure left of them when the
/// server is back. No one waits for this, as going back through a gap closes
/// it too, so it takes turns with the search backfill.
async fn bridge_old_history(running: Arc<Running>) {
    let account = &running.account;
    let seat = account.backfill_turns().bridging_seat(account.id().clone());
    let sync_states = running.control().subscribe_to_states();
    let mut caught_up = running.control().caught_up.subscribe();
    let mut recoveries = running.control().subscribe_to_recoveries();
    let mut history_gaps = running.control().history_gaps.subscribe();
    loop {
        let moved_on = tokio::select! {
            moved_on = caught_up.changed() => moved_on,
            moved_on = recoveries.changed() => moved_on,
            moved_on = history_gaps.changed() => moved_on,
        };
        if moved_on.is_err() {
            return;
        }
        let timelines = &running.session.timelines;
        if let Err(error) = timelines.bridge_old_history(&seat, &sync_states).await {
            eprintln!("meteor: connecting old history failed: {}", error.message);
        }
    }
}

/// Sends what the machine wants sent, starting with the keys of a new device.
/// A failure of the setup is no reason to keep the rooms from syncing, and it
/// gets its next chance when the server is back.
async fn run_crypto(running: Arc<Running>) {
    let session = &running.session;
    let outgoing = session.security.outgoing();
    let auth = running.account.take_login_auth();
    let secrets = running.account.take_login_secrets();
    let setting_up = async {
        let mut recoveries = running.control().subscribe_to_recoveries();
        loop {
            let set_up = set_up_crypto(session, outgoing, auth.clone(), secrets.as_deref()).await;
            running.control().set_up_tried.send_replace(true);
            let set_up = match set_up {
                Ok(()) => session.security.set_up().await.map_err(|e| e.to_string()),
                Err(error) => Err(error.to_string()),
            };
            let Err(error) = set_up else {
                return;
            };
            eprintln!("meteor: setting up encryption failed: {error}");
            if recoveries.changed().await.is_err() {
                return;
            }
        }
    };
    let recoveries = running.control().subscribe_to_recoveries();
    tokio::join!(
        outgoing.run(),
        setting_up,
        session.security.clone().run(recoveries),
        publish_security(&running),
    );
}

/// What the user sees of encryption, whenever it changes. A status is read
/// when its turn comes, so a burst of changes makes few of them.
async fn publish_security(running: &Running) {
    let security = &running.session.security;
    let account = &running.account;
    let mut status = security.status_changes();
    let mut identities = security.identity_changes();
    let mut warnings = security.identity_warning_changes();
    let mut flow_rooms = security.verification_rooms();
    loop {
        tokio::select! {
            changed = status.changed() => {
                if changed.is_err() {
                    return;
                }
                status.mark_unchanged();
                account.emit(AccountEvent::VerificationStatus(security.status().await));
            }
            changed = identities.changed() => {
                if changed.is_err() {
                    return;
                }
                identities.mark_unchanged();
                if let Some(change) = security.take_identity_changes() {
                    account.emit(AccountEvent::UserIdentitiesChanged(
                        UserIdentitiesChangedData {
                            user_ids: change.user_ids.iter().map(ToString::to_string).collect(),
                            own_identity_changed: change.own_identity_changed,
                        },
                    ));
                }
            }
            changed = warnings.changed() => {
                if changed.is_err() {
                    return;
                }
                warnings.mark_unchanged();
                for change in security.take_identity_warning_changes() {
                    account.emit(AccountEvent::RoomIdentityWarnings(change));
                }
            }
            changed = flow_rooms.changed() => {
                if changed.is_err() {
                    return;
                }
                let rooms = flow_rooms.borrow_and_update().clone();
                running.control().set_pinned_rooms(rooms);
            }
        }
    }
}

async fn set_up_crypto(
    session: &Session,
    outgoing: &OutgoingRequests,
    auth: Option<AuthData>,
    secrets: Option<&SecretsBundle>,
) -> Result<(), CryptoError> {
    if let Some(secrets) = secrets {
        session.crypto.import_login_secrets(secrets).await?;
    }
    session.crypto.upload_device_keys(&session.net).await?;
    session
        .crypto
        .bootstrap_cross_signing_if_needed(&session.net, outgoing, auth)
        .await?;
    session.crypto.update_own_verification().await;
    Ok(())
}

/// A restored session skipped the check of a login, so a server that dropped
/// sliding sync is told here instead of sync silently never working. One that
/// can't be reached goes on, for the connections to deal with.
async fn wait_until_sliding_sync_supported(running: &Running) {
    let net = &running.session.net;
    let mut retry_now = running.control().retry_now.subscribe();
    while matches!(net.supports_sliding_sync().await, Ok(false)) {
        running.report(|health| health.on_unsupported(true));
        let _ = retry_now.changed().await;
        net.forget_supported_versions().await;
    }
    running.report(|health| health.on_unsupported(false));
}

/// Why a pair of connections went down.
pub(super) enum PairEnd {
    SessionOver,
    /// Nothing is lost: the next pair goes on from what is stored.
    Failed(String),
}

impl From<SyncEnd> for PairEnd {
    fn from(end: SyncEnd) -> Self {
        match end {
            SyncEnd::SessionInvalid => Self::SessionOver,
            SyncEnd::Failed(error) => Self::Failed(error.to_string()),
        }
    }
}

struct E2eeLink<'a>(&'a Running);

impl E2eeHost for E2eeLink<'_> {
    async fn wait(&self, connection: &Connection, backoff: Backoff) {
        self.0.wait_out(Link::E2ee, connection, backoff).await;
    }

    async fn until_reachable(&self, connection: &Connection) {
        self.0.until_reachable(Link::E2ee, connection).await;
    }

    fn resuming(&self, connection: &Connection) {
        self.0.resuming(Link::E2ee, connection);
    }

    async fn deliver(&self, changes: E2eeChanges) {
        let session = &self.0.session;
        session.calls.on_to_device_events(&changes.to_device_events);
        session
            .security
            .on_to_device_events(&changes.to_device_events)
            .await;
        self.0.progressed(Link::E2ee, false);
    }
}

async fn run_e2ee(running: &Running, generation: Generation) -> PairEnd {
    let session = &running.session;
    let sync = E2eeSync::resume(
        session.crypto.clone(),
        session.net.clone(),
        (*session.store).clone(),
        generation,
    )
    .await;
    match sync {
        Ok(sync) => sync.run(&E2eeLink(running)).await.into(),
        Err(error) => PairEnd::Failed(error.to_string()),
    }
}

/// Says that the connections are down, however they went: the end of the
/// account drops them like everything else.
struct Connected<'a>(&'a SyncControl);

impl<'a> Connected<'a> {
    fn new(control: &'a SyncControl) -> Self {
        control.connected.send_replace(true);
        Self(control)
    }
}

impl Drop for Connected<'_> {
    fn drop(&mut self) {
        self.0.connected.send_replace(false);
    }
}

/// Dropping a pair half way is safe at any point, as with a crash: each round
/// is committed whole, and what is not goes out again.
async fn keep_connected(running: Arc<Running>) {
    let Some(requests) = running.control().take_subscription_requests() else {
        return;
    };
    let mut subscriptions = RoomSubscriptions::new(requests);
    let mut wanted = running.control().wanted.subscribe();
    // The senders below are in `running`.
    while wanted.wait_for(|wanted| *wanted).await.is_ok() {
        let connected = Connected::new(running.control());
        let pair = ConnectionPair {
            running: &running,
            subscriptions: &mut subscriptions,
        };
        let keeping = keep_pairs_running(&running, pair);
        tokio::select! {
            biased;
            _ = wanted.wait_for(|wanted| !*wanted) => {}
            () = keeping => return,
        }
        drop(connected);
        running.report(SyncHealth::on_stopped);
    }
}

/// A pair of connections, as what [`keep_pairs_running`] restarts.
trait Pair {
    fn run(&mut self, generation: Generation) -> impl Future<Output = PairEnd> + Send;
}

struct ConnectionPair<'a> {
    running: &'a Arc<Running>,
    subscriptions: &'a mut RoomSubscriptions,
}

impl Pair for ConnectionPair<'_> {
    async fn run(&mut self, generation: Generation) -> PairEnd {
        tokio::select! {
            end = rooms_sync::run(self.running, generation, self.subscriptions) => end,
            end = run_e2ee(self.running, generation) => end,
        }
    }
}

/// The two connections go down together: each new pair starts from what is
/// stored under a new generation, so nothing of an old one can come back in
/// between. Returns only when the session is over.
async fn keep_pairs_running(running: &Arc<Running>, mut pair: impl Pair) {
    wait_until_sliding_sync_supported(running).await;
    let mut generation = Generation::default();
    let mut restarts = 0;
    loop {
        generation = generation.next();
        let caught_up = running.control().caught_up.subscribe();
        let reason = match pair.run(generation).await {
            PairEnd::SessionOver => {
                (running.on_session_over)(running.account.id().clone());
                return;
            }
            PairEnd::Failed(reason) => reason,
        };
        eprintln!("meteor: sync stopped and restarts: {reason}");
        if caught_up.has_changed().unwrap_or(false) {
            restarts = 0;
        }
        let delay = exponential(restarts, RESTART_BASE_DELAY, RESTART_MAX_DELAY);
        restarts = restarts.saturating_add(1);
        let at = SystemTime::now() + delay;
        running.report(|health| health.on_restart_due(at, (ErrorCode::Unknown, reason)));
        let mut retry_now = running.control().retry_now.subscribe();
        until_told_otherwise(&mut retry_now, delay).await;
    }
}

/// What the rooms connection needs done outside of its loop.
pub(super) fn reload_members_of(running: &Arc<Running>, rooms: Vec<OwnedRoomId>) {
    for room_id in rooms {
        let running = running.clone();
        running.account.tasks().clone().spawn(async move {
            let reloaded =
                members::reload_members(&running.session, &room_id, SendOptions::until_cancelled())
                    .await;
            match reloaded {
                Ok(_) => running.session.security.on_members_changed(&room_id).await,
                Err(error) => {
                    eprintln!("meteor: fetching the members of {room_id} failed: {error}")
                }
            }
        });
    }
}

#[cfg(test)]
#[path = "supervision_tests.rs"]
mod tests;
