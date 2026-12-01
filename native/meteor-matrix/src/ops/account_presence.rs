//! User presence: answers lookups for profile, member and direct chat views,
//! and reports the account's own presence.
//!
//! Sliding sync has no presence extension, so other users' presence is fetched
//! on demand with `GET /presence` and cached for `PRESENCE_TTL`, and our own is
//! set with `PUT /presence` and re-sent periodically. Lookups for many users
//! at once are answered from the cache and refreshed in the background, with
//! changes pushed to Dart in batches instead of one event per user.
//!
//! Everything here is the session's, and the tasks that fill and empty it are
//! the account's, so ending the account ends all of it at once.

use super::support::{own_user, session_of, while_running};
use crate::accounts::{Account, AccountEvent};
use crate::error::Context;
use crate::error::OpError;
use crate::runtime::Session;
use futures_util::{StreamExt, stream};
use meteor_dto::{PresenceStateData, UserPresenceData};
use meteor_net::SendOptions;
use meteor_rules::text::trimmed_non_empty;
use ruma::{
    UserId,
    api::client::presence::{get_presence, set_presence},
    presence::PresenceState,
};
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::{
    sync::{Notify, watch},
    time::MissedTickBehavior,
};

const PRESENCE_BATCH_WINDOW: Duration = Duration::from_millis(300);
/// Servers recompute `last_active_ago` for every presence push, so the derived
/// timestamp jitters by the request latency; smaller shifts are not news.
const LAST_ACTIVE_TOLERANCE_MILLIS: i64 = 60_000;

/// How long a fetched presence is trusted before the next lookup asks the
/// server again.
const PRESENCE_TTL: Duration = Duration::from_secs(60);
/// Bounds the background refresh triggered by one batch lookup (e.g. a long
/// member list) and how many of its requests run at once.
const MAX_BACKGROUND_LOOKUPS: usize = 50;
const BACKGROUND_LOOKUP_CONCURRENCY: usize = 4;
/// Servers time out `online` after a few minutes without activity; without a
/// `/sync` carrying `set_presence`, our own presence has to be re-sent.
const OWN_PRESENCE_HEARTBEAT: Duration = Duration::from_secs(180);

/// For the test that waits for beats. Any other would only have them taking
/// the answers it set up for its own requests.
#[cfg(test)]
#[derive(Default)]
pub(crate) struct TestHeartbeat(std::sync::OnceLock<Duration>);

#[cfg(test)]
impl TestHeartbeat {
    pub(crate) fn set(period: Duration) {
        let set = crate::testing::scope::part::<Self>().0.set(period);
        assert!(set.is_ok(), "a test sets its heartbeat once");
    }
}

fn heartbeat_period() -> Duration {
    #[cfg(test)]
    if let Some(period) = crate::testing::scope::part::<TestHeartbeat>().0.get() {
        return *period;
    }
    OWN_PRESENCE_HEARTBEAT
}

struct CachedPresence {
    presence: UserPresenceData,
    fetched_at: Instant,
}

impl CachedPresence {
    fn is_fresh(&self) -> bool {
        self.fetched_at.elapsed() < PRESENCE_TTL
    }
}

/// What the session knows and owes of presence.
#[derive(Default)]
pub(super) struct Presence {
    cache: Mutex<HashMap<String, CachedPresence>>,
    in_flight: Mutex<HashSet<String>>,
    pending: Mutex<PresenceBatch>,
    changes: Notify,
    /// The presence Dart last reported. Until it does, the heartbeat must not
    /// touch our presence, or a user who turned sharing off would flash online
    /// on every app start.
    own: Mutex<Option<PresenceState>>,
}

/// Every lock here guards plain data that stays consistent between
/// statements, so a panic elsewhere must not stop the rest from working.
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Latest-wins collection of presence changes waiting to be pushed to Dart.
#[derive(Default)]
struct PresenceBatch {
    pending: HashMap<String, UserPresenceData>,
}

impl PresenceBatch {
    fn push(&mut self, presence: UserPresenceData) {
        self.pending.insert(presence.user_id.clone(), presence);
    }

    fn take(&mut self) -> Vec<UserPresenceData> {
        let mut batch: Vec<_> = self.pending.drain().map(|(_, presence)| presence).collect();
        batch.sort_by(|left, right| left.user_id.cmp(&right.user_id));
        batch
    }
}

impl Presence {
    /// Caches fresh presence and queues it for Dart when it differs from what
    /// Dart already has.
    fn record(&self, presence: UserPresenceData) {
        if self.cache(&presence) {
            lock(&self.pending).push(presence);
            self.changes.notify_one();
        }
    }

    /// Whether `presence` changed what Dart was told.
    fn cache(&self, presence: &UserPresenceData) -> bool {
        let mut cache = lock(&self.cache);
        let previous = cache
            .get(&presence.user_id)
            .map(|cached| cached.presence.clone());
        let changed = is_meaningful_change(previous.as_ref(), presence);
        // A jittered `last_active` keeps the previous value so Dart and the
        // cache agree, but the lookup still counts as fresh.
        let cached = match previous {
            Some(previous) if !changed => previous,
            _ => presence.clone(),
        };
        cache.insert(
            presence.user_id.clone(),
            CachedPresence {
                presence: cached,
                fetched_at: Instant::now(),
            },
        );
        changed
    }

    fn cached(&self, user_id: &str) -> Option<UserPresenceData> {
        Some(lock(&self.cache).get(user_id)?.presence.clone())
    }

    fn fresh(&self, user_id: &str) -> Option<UserPresenceData> {
        let cache = lock(&self.cache);
        let cached = cache.get(user_id)?;
        cached.is_fresh().then(|| cached.presence.clone())
    }

    fn reported_own(&self) -> Option<PresenceState> {
        lock(&self.own).clone()
    }
}

fn unix_millis_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since_epoch| {
            i64::try_from(since_epoch.as_millis()).unwrap_or(i64::MAX)
        })
}

fn presence_state_data(state: &PresenceState) -> PresenceStateData {
    match state {
        PresenceState::Online => PresenceStateData::Online,
        PresenceState::Unavailable => PresenceStateData::Unavailable,
        PresenceState::Offline => PresenceStateData::Offline,
        _ => PresenceStateData::Unknown,
    }
}

/// `last_active_ago` is relative to when the server sent it, so it is only
/// turned into a timestamp for fresh data from a direct lookup.
fn presence_data(
    user_id: &UserId,
    state: &PresenceState,
    last_active_ago_millis: Option<u64>,
    currently_active: Option<bool>,
    status_msg: Option<String>,
    received_at_millis: i64,
) -> UserPresenceData {
    UserPresenceData {
        user_id: user_id.to_string(),
        presence: presence_state_data(state),
        last_active_millis: last_active_ago_millis
            .map(|ago| received_at_millis.saturating_sub(i64::try_from(ago).unwrap_or(i64::MAX))),
        currently_active: currently_active.unwrap_or(false),
        status_msg: trimmed_non_empty(status_msg),
    }
}

fn unknown_presence(user_id: &str) -> UserPresenceData {
    UserPresenceData {
        user_id: user_id.to_owned(),
        presence: PresenceStateData::Unknown,
        last_active_millis: None,
        currently_active: false,
        status_msg: None,
    }
}

fn is_meaningful_change(previous: Option<&UserPresenceData>, next: &UserPresenceData) -> bool {
    let Some(previous) = previous else {
        return true;
    };
    if previous.presence != next.presence
        || previous.currently_active != next.currently_active
        || previous.status_msg != next.status_msg
    {
        return true;
    }
    match (previous.last_active_millis, next.last_active_millis) {
        (Some(previous), Some(next)) => (next - previous).abs() > LAST_ACTIVE_TOLERANCE_MILLIS,
        (previous, next) => previous.is_some() != next.is_some(),
    }
}

/// Pushes the presence changes of the session to Dart, a window's worth at a
/// time.
pub(crate) async fn push_presence_changes(account: Arc<Account>, session: Arc<Session>) {
    let presence = session.account.presence.clone();
    loop {
        presence.changes.notified().await;
        tokio::time::sleep(PRESENCE_BATCH_WINDOW).await;
        let batch = lock(&presence.pending).take();
        if !batch.is_empty() {
            account.emit(AccountEvent::PresenceChanged(batch));
        }
    }
}

/// Presence for many users without waiting for the network: the last fetched
/// value, if any. Users without a fresh value are looked up in the background
/// and arrive as `presence_changed`.
pub fn user_presences(
    account: &Account,
    user_ids: Vec<String>,
) -> Result<Vec<UserPresenceData>, OpError> {
    let session = session_of(account)?;
    let presence = session.account.presence.clone();
    let stale_user_ids: Vec<String> = user_ids
        .iter()
        .filter(|user_id| presence.fresh(user_id).is_none())
        .take(MAX_BACKGROUND_LOOKUPS)
        .cloned()
        .collect();
    if !stale_user_ids.is_empty() {
        account.tasks().spawn(look_up(session, stale_user_ids));
    }
    Ok(user_ids
        .into_iter()
        .map(|user_id| {
            presence
                .cached(&user_id)
                .unwrap_or_else(|| unknown_presence(&user_id))
        })
        .collect())
}

async fn look_up(session: Arc<Session>, user_ids: Vec<String>) {
    stream::iter(user_ids)
        .for_each_concurrent(BACKGROUND_LOOKUP_CONCURRENCY, |user_id| {
            let session = session.clone();
            async move {
                let presence = &session.account.presence;
                if !lock(&presence.in_flight).insert(user_id.clone()) {
                    return;
                }
                presence.record(fetch_presence(&session, &user_id).await);
                lock(&presence.in_flight).remove(&user_id);
            }
        })
        .await;
}

/// Presence for one user, asking the server unless a lookup within
/// `PRESENCE_TTL` already answered it.
pub async fn user_presence(
    account: &Account,
    user_id: String,
) -> Result<UserPresenceData, OpError> {
    let session = session_of(account)?;
    let presence = &session.account.presence;
    if let Some(fresh) = presence.fresh(&user_id) {
        return Ok(fresh);
    }
    UserId::parse(&user_id)
        .map_err(|error| OpError::invalid(format!("Invalid user id: {error}")))?;
    let fetched = while_running(account, fetch_presence(&session, &user_id)).await?;
    presence.record(fetched.clone());
    Ok(presence.cached(&user_id).unwrap_or(fetched))
}

async fn fetch_presence(session: &Session, user_id: &str) -> UserPresenceData {
    let Ok(parsed_user_id) = UserId::parse(user_id) else {
        return unknown_presence(user_id);
    };
    match session
        .net
        .send(get_presence::v3::Request::new(parsed_user_id.clone()))
        .await
    {
        Ok(response) => presence_data(
            &parsed_user_id,
            &response.presence,
            response
                .last_active_ago
                .map(|ago| u64::try_from(ago.as_millis()).unwrap_or(u64::MAX)),
            response.currently_active,
            response.status_msg,
            unix_millis_now(),
        ),
        // Servers with presence disabled, or that hide it from users not
        // sharing a room, reject the lookup; that is "unknown", not an error.
        Err(_) => unknown_presence(user_id),
    }
}

/// Remembers the presence for the heartbeat and sets it on the server right
/// away.
pub async fn set_own_presence(account: &Account, presence: String) -> Result<(), OpError> {
    let state = PresenceState::from(presence.as_str());
    if !matches!(
        state,
        PresenceState::Online | PresenceState::Unavailable | PresenceState::Offline
    ) {
        return Err(OpError::invalid(format!("Unsupported presence: {state}")));
    }
    let session = session_of(account)?;
    *lock(&session.account.presence.own) = Some(state.clone());
    while_running(account, send_own_presence(&session, state)).await?
}

async fn send_own_presence(session: &Session, state: PresenceState) -> Result<(), OpError> {
    let user_id = own_user(session)?;
    // Setting presence replaces the status message, so carry over the one set
    // from this or another client.
    let status_msg = match session.account.presence.fresh(user_id.as_str()) {
        Some(presence) => presence.status_msg,
        None => session
            .net
            .send(get_presence::v3::Request::new(user_id.clone()))
            .await
            .ok()
            .and_then(|response| trimmed_non_empty(response.status_msg)),
    };
    let mut request = set_presence::v3::Request::new(user_id, state);
    request.status_msg = status_msg;
    let options = SendOptions::waiting_out_rate_limits();
    session
        .net
        .send_with(request, options)
        .await
        .map(|_| ())
        .context("Failed to set presence")
}

/// Re-sends `online` / `unavailable` before the server times it out, for as
/// long as the account syncs.
pub(crate) async fn keep_own_presence_alive(session: Arc<Session>, syncing: watch::Receiver<bool>) {
    heartbeat(syncing, || repeat_own_presence(&session)).await;
}

async fn repeat_own_presence(session: &Session) {
    let state = session.account.presence.reported_own();
    if let Some(state) = state.filter(needs_repeating) {
        // The next beat tries again, and until then the server keeps showing
        // what it has.
        let _ = send_own_presence(session, state).await;
    }
}

/// An explicit `offline` (sharing turned off) does not expire, so it is not
/// repeated.
fn needs_repeating(state: &PresenceState) -> bool {
    matches!(state, PresenceState::Online | PresenceState::Unavailable)
}

/// Beats every `OWN_PRESENCE_HEARTBEAT` while `syncing` holds. Stopping and
/// starting again starts a full period: `set_own_presence` is what says so
/// right away.
async fn heartbeat<Beat: Future<Output = ()>>(
    mut syncing: watch::Receiver<bool>,
    beat: impl Fn() -> Beat,
) {
    while syncing.wait_for(|syncing| *syncing).await.is_ok() {
        let mut beats = tokio::time::interval(heartbeat_period());
        beats.set_missed_tick_behavior(MissedTickBehavior::Delay);
        beats.tick().await;
        let beating = async {
            loop {
                beats.tick().await;
                beat().await;
            }
        };
        tokio::select! {
            () = beating => {}
            result = syncing.wait_for(|syncing| !*syncing) => {
                if result.is_err() {
                    return;
                }
            }
        }
    }
}

#[cfg(test)]
#[path = "account_presence_tests.rs"]
mod tests;
