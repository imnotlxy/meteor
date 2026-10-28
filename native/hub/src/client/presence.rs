//! User presence: tracks `m.presence` from sync, answers lookups for profile,
//! member and direct chat views, and reports the account's own presence.
//!
//! Sync can deliver presence for hundreds of users at once, so changes are
//! collected and pushed to Dart in batches instead of one event per user.

use super::session::current_client;
use crate::dto::{PresenceStateData, UserPresenceData};
use crate::ffi::events;
use matrix_sdk::{
    Client,
    ruma::{
        OwnedUserId, UserId,
        api::client::presence::{get_presence, set_presence},
        events::presence::PresenceEvent,
        presence::PresenceState,
    },
};
use once_cell::sync::Lazy;
use std::{
    collections::HashMap,
    sync::{
        Mutex,
        atomic::{AtomicU8, Ordering},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

const PRESENCE_BATCH_WINDOW: Duration = Duration::from_millis(300);
/// Servers recompute `last_active_ago` for every presence push, so the derived
/// timestamp jitters by the request latency; smaller shifts are not news.
const LAST_ACTIVE_TOLERANCE_MILLIS: i64 = 60_000;

static PRESENCE_CACHE: Lazy<Mutex<HashMap<String, UserPresenceData>>> =
    Lazy::new(|| Mutex::new(HashMap::new()));
static PENDING_PRESENCE: Lazy<Mutex<PresenceBatch>> =
    Lazy::new(|| Mutex::new(PresenceBatch::default()));
static PRESENCE_PENDING: Lazy<Notify> = Lazy::new(Notify::new);

/// Until Dart reports the app state, syncs must not touch our presence, or a
/// user who turned sharing off would flash online on every app start.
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
/// turned into a timestamp for fresh data (sync or a direct lookup).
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
        let changed = is_meaningful_change(cache.get(&presence.user_id), &presence);
        if changed {
            cache.insert(presence.user_id.clone(), presence.clone());
        }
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
    PRESENCE_CACHE.lock().ok()?.get(user_id).cloned()
}

pub(super) fn clear_presence_state() {
    if let Ok(mut cache) = PRESENCE_CACHE.lock() {
        cache.clear();
    }
    if let Ok(mut pending) = PENDING_PRESENCE.lock() {
        pending.take();
    }
}

pub(super) fn register_presence_handler(client: &Client) {
    client.add_event_handler(|event: PresenceEvent| async move {
        let content = event.content;
        record_presence(presence_data(
            &event.sender,
            &content.presence,
            content.last_active_ago.map(u64::from),
            content.currently_active,
            content.status_msg,
            unix_millis_now(),
        ));
    });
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

/// The presence state to announce with each sync request.
pub(super) fn sync_presence() -> PresenceState {
    match OWN_PRESENCE.load(Ordering::Relaxed) {
        OWN_PRESENCE_ONLINE => PresenceState::Online,
        OWN_PRESENCE_UNAVAILABLE => PresenceState::Unavailable,
        // `offline` tells the server that syncing does not change presence.
        _ => PresenceState::Offline,
    }
}

/// Presence for many users without network requests: fresh data from sync,
/// otherwise the last state persisted by the SDK, whose `last_active_ago` is
/// stale and therefore dropped.
pub async fn user_presences(user_ids: Vec<String>) -> Result<Vec<UserPresenceData>, String> {
    let client = current_client().await?;
    let mut stored = stored_presences(&client, &user_ids).await;
    Ok(user_ids
        .into_iter()
        .map(|user_id| {
            cached_presence(&user_id)
                .or_else(|| stored.remove(&user_id))
                .unwrap_or_else(|| unknown_presence(&user_id))
        })
        .collect())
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

/// Presence for one user, asking the server when sync has not delivered a
/// fresh value yet (e.g. right after a restart).
pub async fn user_presence(user_id: String) -> Result<UserPresenceData, String> {
    if let Some(presence) = cached_presence(&user_id) {
        return Ok(presence);
    }
    let client = current_client().await?;
    let parsed_user_id =
        UserId::parse(&user_id).map_err(|error| format!("Invalid user id: {error}"))?;
    let presence = match client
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
            let mut stored = stored_presences(&client, std::slice::from_ref(&user_id)).await;
            stored
                .remove(&user_id)
                .unwrap_or_else(|| unknown_presence(&user_id))
        }
    };
    record_presence(presence.clone());
    Ok(presence)
}

fn own_presence_code(state: &PresenceState) -> Result<u8, String> {
    match state {
        PresenceState::Online => Ok(OWN_PRESENCE_ONLINE),
        PresenceState::Unavailable => Ok(OWN_PRESENCE_UNAVAILABLE),
        PresenceState::Offline => Ok(OWN_PRESENCE_OFFLINE),
        other => Err(format!("Unsupported presence: {other}")),
    }
}

/// Remembers the presence to announce with future syncs and sets it on the
/// server right away, since the app may be suspended before the next sync.
pub async fn set_own_presence(presence: String) -> Result<(), String> {
    let state = PresenceState::from(presence.as_str());
    let code = own_presence_code(&state)?;
    OWN_PRESENCE.store(code, Ordering::Relaxed);

    let Ok(client) = current_client().await else {
        return Ok(());
    };
    let Some(user_id) = client.user_id().map(UserId::to_owned) else {
        return Ok(());
    };
    // Setting presence replaces the status message, so carry over the one set
    // from this or another client.
    let status_msg = match cached_presence(user_id.as_str()) {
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
        .map_err(|error| format!("Failed to set presence: {error}"))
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
