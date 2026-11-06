//! User presence: answers lookups for profile, member and direct chat views,
//! and reports the account's own presence.
//!
//! Sliding sync has no presence extension, so other users' presence is fetched
//! on demand with `GET /presence` and cached for `PRESENCE_TTL`, and our own is
//! set with `PUT /presence` and re-sent periodically. Lookups for many users
//! at once are answered from the cache and refreshed in the background, with
//! changes pushed to Dart in batches instead of one event per user.

use crate::client::session::lifecycle::{
    check_session, current_client, current_session, issuing_session,
};
use crate::client::session::registry;
use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use crate::client::session::tasks::SessionTasks;
use crate::client::text::trimmed_non_empty;
use crate::dto::{PresenceStateData, UserPresenceData};
use crate::error::{HubError, HubResult};
use crate::ffi::events;
use futures_util::{StreamExt, stream};
use matrix_sdk::{
    Client,
    ruma::{
        OwnedUserId, UserId,
        api::client::presence::{get_presence, set_presence},
        presence::PresenceState,
    },
};
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::Notify;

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

struct CachedPresence {
    presence: UserPresenceData,
    fetched_at: Instant,
}

impl CachedPresence {
    fn is_fresh(&self) -> bool {
        self.fetched_at.elapsed() < PRESENCE_TTL
    }
}

static PRESENCE_CACHE: SessionLocal<Mutex<HashMap<String, CachedPresence>>> =
    SessionLocal::new(|| Mutex::new(HashMap::new()));
/// Keyed by session too, so that a lookup still running for an ended session
/// does not hold back the same user's lookup in the next one.
static PRESENCE_LOOKUPS_IN_FLIGHT: SessionLocal<Mutex<HashSet<(u64, String)>>> =
    SessionLocal::new(|| Mutex::new(HashSet::new()));
static PENDING_PRESENCE: SessionLocal<Mutex<PresenceBatch>> =
    SessionLocal::new(|| Mutex::new(PresenceBatch::default()));
static PRESENCE_PENDING: SessionLocal<Notify> = SessionLocal::new(Notify::new);

/// The presence Dart last reported, with the session it was reported in.
/// Until Dart reports it for the running session, the heartbeat must not
/// touch our presence, or a user who turned sharing off would flash online on
/// every app start, or with the presence of the account signed in before.
static OWN_PRESENCE: SessionLocal<Mutex<Option<(u64, PresenceState)>>> =
    SessionLocal::new(|| Mutex::new(None));

/// Every lock here guards plain data that stays consistent between
/// statements, so a panic elsewhere must not stop logout from clearing it.
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Latest-wins collection of presence changes waiting to be pushed to Dart,
/// each with the session it was looked up in.
#[derive(Default)]
struct PresenceBatch {
    pending: HashMap<String, (u64, UserPresenceData)>,
}

impl PresenceBatch {
    fn push(&mut self, session: u64, presence: UserPresenceData) {
        self.pending
            .insert(presence.user_id.clone(), (session, presence));
    }

    /// Everything pending, of which only `session`'s changes are returned.
    fn take(&mut self, session: u64) -> Vec<UserPresenceData> {
        let mut batch: Vec<_> = self
            .pending
            .drain()
            .filter(|(_, (looked_up_in, _))| *looked_up_in == session)
            .map(|(_, (_, presence))| presence)
            .collect();
        batch.sort_by(|left, right| left.user_id.cmp(&right.user_id));
        batch
    }

    fn clear(&mut self) {
        self.pending.clear();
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

/// Caches fresh presence looked up in `session` and queues it for Dart when
/// it differs from what Dart already has. A lookup that outlived its session
/// is dropped: checked under the cache lock and again under the batch lock,
/// which the logout clearing them takes after replacing the session.
fn record_presence(presence: UserPresenceData, session: u64) {
    if cache_presence(&presence, session) {
        queue_presence(presence, session);
    }
}

/// Whether `presence` changed what Dart was told.
fn cache_presence(presence: &UserPresenceData, session: u64) -> bool {
    let presence_cache = PRESENCE_CACHE.current();
    let mut cache = lock(&presence_cache);
    if check_session(Some(session)).is_err() {
        return false;
    }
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

fn queue_presence(presence: UserPresenceData, session: u64) {
    {
        let pending_presence = PENDING_PRESENCE.current();
        let mut pending = lock(&pending_presence);
        if check_session(Some(session)).is_err() {
            return;
        }
        pending.push(session, presence);
    }
    PRESENCE_PENDING.current().notify_one();
}

fn cached_presence(user_id: &str) -> Option<UserPresenceData> {
    Some(
        lock(&PRESENCE_CACHE.current())
            .get(user_id)?
            .presence
            .clone(),
    )
}

fn fresh_cached_presence(user_id: &str) -> Option<UserPresenceData> {
    let presence_cache = PRESENCE_CACHE.current();
    let cache = lock(&presence_cache);
    let cached = cache.get(user_id)?;
    cached.is_fresh().then(|| cached.presence.clone())
}

/// Runs once the session has been replaced, see [`record_presence`].
pub(in crate::client) fn clear_presence_state(ended: &Session) {
    lock(&PRESENCE_CACHE.of(ended)).clear();
    lock(&PENDING_PRESENCE.of(ended)).clear();
    *lock(&OWN_PRESENCE.of(ended)) = None;
}

/// Pushes the presence changes looked up in `session` to Dart.
pub(in crate::client) fn spawn_presence_batch_worker(session: u64, tasks: &SessionTasks) {
    let pending_changes = PRESENCE_PENDING.current();
    let pending_presence = PENDING_PRESENCE.current();
    tasks.spawn(async move {
        loop {
            pending_changes.notified().await;
            tokio::time::sleep(PRESENCE_BATCH_WINDOW).await;
            let batch = lock(&pending_presence).take(session);
            if !batch.is_empty() {
                events::presence_changed(&registry::running(), &batch);
            }
        }
    });
}

/// Presence for many users without waiting for the network: the last fetched
/// value, otherwise the last state persisted by the SDK, whose
/// `last_active_ago` is stale and therefore dropped. Users without a fresh
/// value are looked up in the background and arrive as `presence_changed`.
pub async fn user_presences(user_ids: Vec<String>) -> HubResult<Vec<UserPresenceData>> {
    let client = current_client().await?;
    let session = issuing_session().unwrap_or_else(current_session);
    let mut stored = stored_presences(&client, &user_ids).await;
    let stale_user_ids = user_ids
        .iter()
        .filter(|user_id| fresh_cached_presence(user_id).is_none())
        .take(MAX_BACKGROUND_LOOKUPS)
        .cloned()
        .collect();
    spawn_presence_lookups(client, session, stale_user_ids);
    Ok(user_ids
        .into_iter()
        .map(|user_id| {
            cached_presence(&user_id)
                .or_else(|| stored.remove(&user_id))
                .unwrap_or_else(|| unknown_presence(&user_id))
        })
        .collect())
}

fn spawn_presence_lookups(client: Arc<Client>, session: u64, user_ids: Vec<String>) {
    if user_ids.is_empty() {
        return;
    }
    let in_flight = PRESENCE_LOOKUPS_IN_FLIGHT.current();
    crate::client::session::registry::spawn(async move {
        stream::iter(user_ids)
            .for_each_concurrent(BACKGROUND_LOOKUP_CONCURRENCY, |user_id| {
                let client = client.clone();
                let in_flight = in_flight.clone();
                async move {
                    let lookup = (session, user_id);
                    if !lock(&in_flight).insert(lookup.clone()) {
                        return;
                    }
                    let presence = fetch_presence(&client, &lookup.1).await;
                    record_presence(presence, session);
                    lock(&in_flight).remove(&lookup);
                }
            })
            .await;
    });
}

async fn stored_presences(
    client: &Client,
    user_ids: &[String],
) -> HashMap<String, UserPresenceData> {
    let missing: Vec<OwnedUserId> = user_ids
        .iter()
        .filter(|user_id| cached_presence(user_id).is_none())
        .filter_map(|user_id| UserId::parse(user_id).ok())
        .collect();
    if missing.is_empty() {
        return HashMap::new();
    }
    let Ok(events) = client.state_store().get_presence_events(&missing).await else {
        return HashMap::new();
    };
    events
        .into_iter()
        .filter_map(|raw| raw.deserialize().ok())
        .map(|event| {
            let content = event.content;
            let presence = presence_data(
                &event.sender,
                &content.presence,
                None,
                content.currently_active,
                content.status_msg,
                0,
            );
            (presence.user_id.clone(), presence)
        })
        .collect()
}

/// Presence for one user, asking the server unless a lookup within
/// `PRESENCE_TTL` already answered it.
pub async fn user_presence(user_id: String) -> HubResult<UserPresenceData> {
    if let Some(presence) = fresh_cached_presence(&user_id) {
        return Ok(presence);
    }
    let client = current_client().await?;
    let session = issuing_session().unwrap_or_else(current_session);
    UserId::parse(&user_id)
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))?;
    let presence = fetch_presence(&client, &user_id).await;
    record_presence(presence.clone(), session);
    Ok(cached_presence(&user_id).unwrap_or(presence))
}

async fn fetch_presence(client: &Client, user_id: &str) -> UserPresenceData {
    let Ok(parsed_user_id) = UserId::parse(user_id) else {
        return unknown_presence(user_id);
    };
    match client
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
        Err(_) => {
            let user_id = user_id.to_owned();
            let mut stored = stored_presences(client, std::slice::from_ref(&user_id)).await;
            stored
                .remove(&user_id)
                .unwrap_or_else(|| unknown_presence(&user_id))
        }
    }
}

/// Remembers `state` as reported in `session`, unless that session has
/// ended: checked under the lock that clearing on logout takes.
fn remember_own_presence(session: u64, state: PresenceState) -> HubResult<()> {
    let own_presence = OWN_PRESENCE.current();
    let mut own_presence = lock(&own_presence);
    check_session(Some(session))?;
    *own_presence = Some((session, state));
    Ok(())
}

/// What Dart last reported for the running session.
fn reported_own_presence() -> Option<PresenceState> {
    match &*lock(&OWN_PRESENCE.current()) {
        Some((session, state)) if *session == current_session() => Some(state.clone()),
        _ => None,
    }
}

/// Remembers the presence for the heartbeat and sets it on the server right
/// away.
pub async fn set_own_presence(presence: String) -> HubResult<()> {
    let state = PresenceState::from(presence.as_str());
    if !matches!(
        state,
        PresenceState::Online | PresenceState::Unavailable | PresenceState::Offline
    ) {
        return Err(HubError::invalid(format!("Unsupported presence: {state}")));
    }
    remember_own_presence(
        issuing_session().unwrap_or_else(current_session),
        state.clone(),
    )?;

    let Ok(client) = current_client().await else {
        return Ok(());
    };
    send_own_presence(&client, state).await
}

/// Re-sends `online` / `unavailable` before the server times it out. An
/// explicit `offline` (sharing turned off) does not expire, so it is not
/// repeated.
pub(in crate::client) fn spawn_own_presence_heartbeat(client: Arc<Client>, tasks: &SessionTasks) {
    tasks.spawn(async move {
        let mut heartbeat = tokio::time::interval(OWN_PRESENCE_HEARTBEAT);
        heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        heartbeat.tick().await;
        loop {
            heartbeat.tick().await;
            if let Some(state @ (PresenceState::Online | PresenceState::Unavailable)) =
                reported_own_presence()
            {
                let _ = send_own_presence(&client, state).await;
            }
        }
    });
}

async fn send_own_presence(client: &Client, state: PresenceState) -> HubResult<()> {
    let Some(user_id) = client.user_id().map(UserId::to_owned) else {
        return Ok(());
    };
    // Setting presence replaces the status message, so carry over the one set
    // from this or another client.
    let status_msg = match fresh_cached_presence(user_id.as_str()) {
        Some(presence) => presence.status_msg,
        None => client
            .send(get_presence::v3::Request::new(user_id.clone()))
            .await
            .ok()
            .and_then(|response| trimmed_non_empty(response.status_msg)),
    };
    let mut request = set_presence::v3::Request::new(user_id, state);
    request.status_msg = status_msg;
    client
        .send(request)
        .await
        .map(|_| ())
        .map_err(|error| HubError::sdk("Failed to set presence", &error))
}

#[cfg(test)]
mod tests {
    use super::{
        LAST_ACTIVE_TOLERANCE_MILLIS, PENDING_PRESENCE, PRESENCE_CACHE, PresenceBatch,
        cache_presence, cached_presence, clear_presence_state, is_meaningful_change, lock,
        presence_data, queue_presence, record_presence, remember_own_presence,
        reported_own_presence, unknown_presence,
    };
    use crate::client::session::lifecycle::{
        MAIN_SESSION_TESTS, current_session, replace_session_for_tests,
    };
    use crate::dto::{PresenceStateData, UserPresenceData};
    use crate::error::HubError;
    use matrix_sdk::ruma::{presence::PresenceState, user_id};

    fn presence(user_id: &str, state: PresenceStateData) -> UserPresenceData {
        UserPresenceData {
            presence: state,
            ..unknown_presence(user_id)
        }
    }

    #[test]
    fn presence_data_trims_the_status_message() {
        let alice = user_id!("@alice:example.org");
        let status = |message: &str| {
            presence_data(
                alice,
                &PresenceState::Online,
                None,
                None,
                Some(message.to_owned()),
                0,
            )
            .status_msg
        };

        assert_eq!(status("  at lunch\n"), Some("at lunch".to_owned()));
        assert_eq!(status(" \t "), None);
    }

    #[test]
    fn presence_data_maps_states_and_last_active() {
        let alice = user_id!("@alice:localhost");
        let online = presence_data(
            alice,
            &PresenceState::Online,
            Some(5_000),
            Some(true),
            Some("Working".to_owned()),
            100_000,
        );
        assert_eq!(online.presence, PresenceStateData::Online);
        assert_eq!(online.last_active_millis, Some(95_000));
        assert!(online.currently_active);
        assert_eq!(online.status_msg.as_deref(), Some("Working"));

        let idle = presence_data(alice, &PresenceState::Unavailable, None, None, None, 0);
        assert_eq!(idle.presence, PresenceStateData::Unavailable);
        assert_eq!(idle.last_active_millis, None);
        assert!(!idle.currently_active);

        let offline = presence_data(
            alice,
            &PresenceState::Offline,
            None,
            None,
            Some("  ".to_owned()),
            0,
        );
        assert_eq!(offline.presence, PresenceStateData::Offline);
        assert_eq!(offline.status_msg, None);

        let custom = presence_data(alice, &PresenceState::from("busy"), None, None, None, 0);
        assert_eq!(custom.presence, PresenceStateData::Unknown);
    }

    #[test]
    fn last_active_jitter_is_not_a_change() {
        let previous = UserPresenceData {
            last_active_millis: Some(1_000_000),
            ..presence("@bob:localhost", PresenceStateData::Offline)
        };
        let jittered = UserPresenceData {
            last_active_millis: Some(1_000_000 + LAST_ACTIVE_TOLERANCE_MILLIS),
            ..previous.clone()
        };
        let moved = UserPresenceData {
            last_active_millis: Some(1_000_001 + LAST_ACTIVE_TOLERANCE_MILLIS),
            ..previous.clone()
        };
        assert!(!is_meaningful_change(Some(&previous), &jittered));
        assert!(is_meaningful_change(Some(&previous), &moved));
        assert!(is_meaningful_change(None, &previous));
    }

    #[test]
    fn state_and_status_changes_are_changes() {
        let previous = presence("@bob:localhost", PresenceStateData::Online);
        let idle = presence("@bob:localhost", PresenceStateData::Unavailable);
        let with_status = UserPresenceData {
            status_msg: Some("Lunch".to_owned()),
            ..previous.clone()
        };
        let active = UserPresenceData {
            currently_active: true,
            ..previous.clone()
        };
        assert!(is_meaningful_change(Some(&previous), &idle));
        assert!(is_meaningful_change(Some(&previous), &with_status));
        assert!(is_meaningful_change(Some(&previous), &active));
        assert!(!is_meaningful_change(Some(&previous), &previous.clone()));
    }

    #[tokio::test]
    async fn the_heartbeat_ignores_presence_reported_for_an_ended_session() -> Result<(), HubError>
    {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        remember_own_presence(current_session(), PresenceState::Online)?;
        assert_eq!(reported_own_presence(), Some(PresenceState::Online));

        let ended = current_session();
        replace_session_for_tests();

        assert_eq!(reported_own_presence(), None);
        assert!(remember_own_presence(ended, PresenceState::Unavailable).is_err());
        assert_eq!(reported_own_presence(), None);
        Ok(())
    }

    #[tokio::test]
    async fn a_lookup_that_outlived_its_session_is_dropped() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let ended = current_session();
        replace_session_for_tests();

        record_presence(
            presence("@late:localhost", PresenceStateData::Online),
            ended,
        );

        assert_eq!(cached_presence("@late:localhost"), None);
        assert!(lock(&PENDING_PRESENCE.current()).pending.is_empty());
    }

    /// The order of a lookup that cached its result just before the switch
    /// cleared the cache and the batch, and only queues it afterwards.
    #[tokio::test]
    async fn a_lookup_cached_before_the_switch_queues_nothing_after_it() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let ended = current_session();
        let late = presence("@switched:localhost", PresenceStateData::Online);
        assert!(cache_presence(&late, ended));

        replace_session_for_tests();
        clear_presence_state(&crate::client::session::registry::current());
        queue_presence(late, ended);

        assert!(lock(&PENDING_PRESENCE.current()).pending.is_empty());
    }

    #[test]
    fn a_batch_hands_out_only_its_session_s_changes() {
        let mut batch = PresenceBatch::default();
        batch.push(1, presence("@ended:localhost", PresenceStateData::Online));
        batch.push(2, presence("@current:localhost", PresenceStateData::Online));

        assert_eq!(
            batch.take(2),
            vec![presence("@current:localhost", PresenceStateData::Online)]
        );
        assert!(batch.pending.is_empty());
    }

    #[tokio::test]
    async fn clearing_recovers_poisoned_locks() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        record_presence(
            presence("@poisoned:localhost", PresenceStateData::Online),
            current_session(),
        );
        let poisoner = std::thread::spawn(|| {
            let presence_cache = PRESENCE_CACHE.current();
            let _cache = lock(&presence_cache);
            panic!("poisoning the presence cache");
        });
        assert!(poisoner.join().is_err());
        assert!(PRESENCE_CACHE.current().is_poisoned());

        clear_presence_state(&crate::client::session::registry::current());

        assert_eq!(cached_presence("@poisoned:localhost"), None);
        assert!(lock(&PENDING_PRESENCE.current()).pending.is_empty());
    }

    #[test]
    fn batch_keeps_latest_presence_per_user() {
        let mut batch = PresenceBatch::default();
        batch.push(1, presence("@carol:localhost", PresenceStateData::Online));
        batch.push(1, presence("@bob:localhost", PresenceStateData::Online));
        batch.push(
            1,
            presence("@carol:localhost", PresenceStateData::Unavailable),
        );

        let taken = batch.take(1);
        assert_eq!(
            taken,
            vec![
                presence("@bob:localhost", PresenceStateData::Online),
                presence("@carol:localhost", PresenceStateData::Unavailable),
            ]
        );
        assert!(batch.take(1).is_empty());
    }
}
