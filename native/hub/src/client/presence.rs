//! User presence: answers lookups for profile, member and direct chat views,
//! and reports the account's own presence.
//!
//! Sliding sync has no presence extension, so other users' presence is fetched
//! on demand with `GET /presence` and cached for `PRESENCE_TTL`, and our own is
//! set with `PUT /presence` and re-sent periodically. Lookups for many users
//! at once are answered from the cache and refreshed in the background, with
//! changes pushed to Dart in batches instead of one event per user.

use super::session::{check_issuing_session, current_client};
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
use once_cell::sync::Lazy;
use std::{
    collections::{HashMap, HashSet},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU8, Ordering},
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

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

static PRESENCE_CACHE: Lazy<Mutex<HashMap<String, CachedPresence>>> =
    Lazy::new(|| Mutex::new(HashMap::new()));
static PRESENCE_LOOKUPS_IN_FLIGHT: Lazy<Mutex<HashSet<String>>> =
    Lazy::new(|| Mutex::new(HashSet::new()));
static PENDING_PRESENCE: Lazy<Mutex<PresenceBatch>> =
    Lazy::new(|| Mutex::new(PresenceBatch::default()));
static PRESENCE_PENDING: Lazy<Notify> = Lazy::new(Notify::new);

/// Until Dart reports the app state, the heartbeat must not touch our
/// presence, or a user who turned sharing off would flash online on every
/// app start.
const OWN_PRESENCE_UNREPORTED: u8 = 0;
const OWN_PRESENCE_ONLINE: u8 = 1;
const OWN_PRESENCE_UNAVAILABLE: u8 = 2;
const OWN_PRESENCE_OFFLINE: u8 = 3;
static OWN_PRESENCE: AtomicU8 = AtomicU8::new(OWN_PRESENCE_UNREPORTED);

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

fn non_empty(status_msg: Option<String>) -> Option<String> {
    status_msg.filter(|message| !message.trim().is_empty())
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
        status_msg: non_empty(status_msg),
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

/// Caches fresh presence and queues it for Dart when it differs from what Dart
/// already has.
fn record_presence(presence: UserPresenceData) {
    let changed = {
        let Ok(mut cache) = PRESENCE_CACHE.lock() else {
            return;
        };
        let previous = cache
            .get(&presence.user_id)
            .map(|cached| cached.presence.clone());
        let changed = is_meaningful_change(previous.as_ref(), &presence);
        // A jittered `last_active` keeps the previous value so Dart and the
        // cache agree, but the lookup still counts as fresh.
        let presence = match previous {
            Some(previous) if !changed => previous.clone(),
            _ => presence.clone(),
        };
        cache.insert(
            presence.user_id.clone(),
            CachedPresence {
                presence,
                fetched_at: Instant::now(),
            },
        );
        changed
    };
    if !changed {
        return;
    }
    if let Ok(mut pending) = PENDING_PRESENCE.lock() {
        pending.push(presence);
    }
    PRESENCE_PENDING.notify_one();
}

fn cached_presence(user_id: &str) -> Option<UserPresenceData> {
    Some(PRESENCE_CACHE.lock().ok()?.get(user_id)?.presence.clone())
}

fn fresh_cached_presence(user_id: &str) -> Option<UserPresenceData> {
    let cache = PRESENCE_CACHE.lock().ok()?;
    let cached = cache.get(user_id)?;
    cached.is_fresh().then(|| cached.presence.clone())
}

pub(super) fn clear_presence_state() {
    if let Ok(mut cache) = PRESENCE_CACHE.lock() {
        cache.clear();
    }
    if let Ok(mut pending) = PENDING_PRESENCE.lock() {
        pending.take();
    }
}

pub(super) fn spawn_presence_batch_worker(cancel: CancellationToken) {
    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = PRESENCE_PENDING.notified() => {}
            }
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = tokio::time::sleep(PRESENCE_BATCH_WINDOW) => {}
            }
            let batch = match PENDING_PRESENCE.lock() {
                Ok(mut pending) => pending.take(),
                Err(_) => continue,
            };
            if !batch.is_empty() {
                events::presence_changed(&batch);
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
    let mut stored = stored_presences(&client, &user_ids).await;
    let stale_user_ids = user_ids
        .iter()
        .filter(|user_id| fresh_cached_presence(user_id).is_none())
        .take(MAX_BACKGROUND_LOOKUPS)
        .cloned()
        .collect();
    spawn_presence_lookups(client, stale_user_ids);
    Ok(user_ids
        .into_iter()
        .map(|user_id| {
            cached_presence(&user_id)
                .or_else(|| stored.remove(&user_id))
                .unwrap_or_else(|| unknown_presence(&user_id))
        })
        .collect())
}

fn spawn_presence_lookups(client: Arc<Client>, user_ids: Vec<String>) {
    if user_ids.is_empty() {
        return;
    }
    tokio::spawn(async move {
        stream::iter(user_ids)
            .for_each_concurrent(BACKGROUND_LOOKUP_CONCURRENCY, |user_id| {
                let client = client.clone();
                async move {
                    let claimed = PRESENCE_LOOKUPS_IN_FLIGHT
                        .lock()
                        .is_ok_and(|mut in_flight| in_flight.insert(user_id.clone()));
                    if !claimed {
                        return;
                    }
                    let presence = fetch_presence(&client, &user_id).await;
                    record_presence(presence);
                    if let Ok(mut in_flight) = PRESENCE_LOOKUPS_IN_FLIGHT.lock() {
                        in_flight.remove(&user_id);
                    }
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
    UserId::parse(&user_id)
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))?;
    let presence = fetch_presence(&client, &user_id).await;
    record_presence(presence.clone());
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

fn own_presence_code(state: &PresenceState) -> HubResult<u8> {
    match state {
        PresenceState::Online => Ok(OWN_PRESENCE_ONLINE),
        PresenceState::Unavailable => Ok(OWN_PRESENCE_UNAVAILABLE),
        PresenceState::Offline => Ok(OWN_PRESENCE_OFFLINE),
        other => Err(format!("Unsupported presence: {other}").into()),
    }
}

fn reported_own_presence() -> Option<PresenceState> {
    match OWN_PRESENCE.load(Ordering::Relaxed) {
        OWN_PRESENCE_ONLINE => Some(PresenceState::Online),
        OWN_PRESENCE_UNAVAILABLE => Some(PresenceState::Unavailable),
        OWN_PRESENCE_OFFLINE => Some(PresenceState::Offline),
        _ => None,
    }
}

/// Remembers the presence for the heartbeat and sets it on the server right
/// away.
pub async fn set_own_presence(presence: String) -> HubResult<()> {
    let state = PresenceState::from(presence.as_str());
    let code = own_presence_code(&state)?;
    check_issuing_session()?;
    OWN_PRESENCE.store(code, Ordering::Relaxed);

    let Ok(client) = current_client().await else {
        return Ok(());
    };
    send_own_presence(&client, state).await
}

/// Re-sends `online` / `unavailable` before the server times it out. An
/// explicit `offline` (sharing turned off) does not expire, so it is not
/// repeated.
pub(super) fn spawn_own_presence_heartbeat(client: Arc<Client>, cancel: CancellationToken) {
    tokio::spawn(async move {
        let mut heartbeat = tokio::time::interval(OWN_PRESENCE_HEARTBEAT);
        heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        heartbeat.tick().await;
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = heartbeat.tick() => {}
            }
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
            .and_then(|response| non_empty(response.status_msg)),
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
        LAST_ACTIVE_TOLERANCE_MILLIS, PresenceBatch, is_meaningful_change, presence_data,
        unknown_presence,
    };
    use crate::dto::{PresenceStateData, UserPresenceData};
    use matrix_sdk::ruma::{presence::PresenceState, user_id};

    fn presence(user_id: &str, state: PresenceStateData) -> UserPresenceData {
        UserPresenceData {
            presence: state,
            ..unknown_presence(user_id)
        }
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

    #[test]
    fn batch_keeps_latest_presence_per_user() {
        let mut batch = PresenceBatch::default();
        batch.push(presence("@carol:localhost", PresenceStateData::Online));
        batch.push(presence("@bob:localhost", PresenceStateData::Online));
        batch.push(presence("@carol:localhost", PresenceStateData::Unavailable));

        let taken = batch.take();
        assert_eq!(
            taken,
            vec![
                presence("@bob:localhost", PresenceStateData::Online),
                presence("@carol:localhost", PresenceStateData::Unavailable),
            ]
        );
        assert!(batch.take().is_empty());
    }
}
