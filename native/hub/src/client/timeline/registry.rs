//! The registry of open timelines: creating, handing out, and closing them.

use super::{
    FOCUS_KEY_SEPARATOR, RoomTimelineState, TimelineTarget, is_room_timeline_key,
    retention::{MainTimelineRetention, evict_stale_main_timelines},
    tracking::{Tracking, build_timeline, rehome_timeline, track_timeline},
};
use crate::client::{
    identity_warnings,
    poll_outcomes::clear_poll_outcomes,
    reaction_shortcodes::clear_reaction_shortcodes,
    redactions::clear_redactions,
    session::{
        check_issuing_session, current_client, current_session, is_same_session, issuing_session,
    },
    sync::subscribe_to_room,
    timeline_snapshot, typing,
};
use crate::dto::{ChatMessageData, FocusedTimelineData};
use crate::error::{ErrorCode, HubError, HubResult};
use futures_util::future::{BoxFuture, FutureExt, Shared};
use matrix_sdk::{Client, ruma::OwnedEventId};
use matrix_sdk_ui::timeline::Timeline;
use once_cell::sync::Lazy;
use std::{collections::HashMap, sync::Arc};
use tokio::sync::RwLock;
use tokio_util::sync::CancellationToken;

/// Keyed by [`TimelineTarget::key`], so a room's main timeline, its open
/// thread timelines and any focused timelines live side by side.
pub(super) static ROOM_TIMELINES: Lazy<RwLock<HashMap<String, RoomTimelineEntry>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));

pub(super) enum RoomTimelineEntry {
    Ready(Arc<RoomTimelineState>),
    Creating(TimelineCreation),
}

impl RoomTimelineEntry {
    /// Stops what the entry runs: a ready timeline's subscriptions, or a
    /// creation in progress, whose timeline then never publishes.
    pub(super) fn retire(self) {
        match self {
            Self::Ready(timeline) => timeline.abort_subscriptions(),
            Self::Creating(creation) => creation.cancel(),
        }
    }

    /// The way an entry removed from under `key` goes: once retired, its
    /// snapshot is removed for good, see [`SnapshotItems::publish`].
    ///
    /// [`SnapshotItems::publish`]: crate::client::timeline_snapshot::SnapshotItems::publish
    pub(super) fn teardown(self, key: &str) {
        self.retire();
        timeline_snapshot::remove(key);
    }
}

/// Removes the entry under `key`, if any, and tears it down. The snapshot
/// goes even without an entry: a failed rebuild leaves the snapshot of the
/// timeline it was to replace behind.
pub(super) fn tear_down(timelines: &mut HashMap<String, RoomTimelineEntry>, key: &str) {
    match timelines.remove(key) {
        Some(entry) => entry.teardown(key),
        None => timeline_snapshot::remove(key),
    }
}

pub(super) struct TimelineCreation {
    pub(super) client: Arc<Client>,
    pub(super) timeline: Shared<BoxFuture<'static, HubResult<Arc<RoomTimelineState>>>>,
    /// Set once the session that started the creation ended; a cancelled
    /// creation publishes nothing. Also tells this creation apart from a
    /// later one under the same key.
    pub(super) cancelled: Arc<CancellationToken>,
}

impl TimelineCreation {
    pub(super) fn cancel(&self) {
        self.cancelled.cancel();
    }
}

pub(super) fn timeline_session_ended() -> HubError {
    HubError::new(
        ErrorCode::SessionEnded,
        "The session the timeline was opened in has ended",
    )
}

pub(super) fn timeline_closed() -> HubError {
    HubError::not_found("The timeline was closed before it was ready")
}

pub(in crate::client) async fn cached_last_message(room_id: &str) -> Option<ChatMessageData> {
    let timeline = {
        let timelines = ROOM_TIMELINES.read().await;
        match timelines.get(room_id) {
            Some(RoomTimelineEntry::Ready(timeline)) => Some(timeline.clone()),
            _ => None,
        }
    }?;
    // The room list keeps previewing the latest message that is still there.
    timeline
        .messages
        .read()
        .await
        .iter()
        .rev()
        .find(|message| message.redaction.is_none())
        .cloned()
}

pub(in crate::client) async fn cached_latest_event_id(room_id: &str) -> Option<OwnedEventId> {
    let timeline = {
        let timelines = ROOM_TIMELINES.read().await;
        match timelines.get(room_id) {
            Some(RoomTimelineEntry::Ready(timeline)) => Some(timeline.clone()),
            _ => None,
        }
    }?;
    timeline.timeline.latest_event_id().await
}

/// The events the room's open focused timelines of its main view are loaded
/// around.
pub(in crate::client) async fn open_focused_event_ids(room_id: &str) -> Vec<OwnedEventId> {
    let prefix = format!("{room_id}{FOCUS_KEY_SEPARATOR}");
    ROOM_TIMELINES
        .read()
        .await
        .keys()
        .filter_map(|key| key.strip_prefix(&prefix))
        .filter_map(|event_id| OwnedEventId::try_from(event_id).ok())
        .collect()
}

pub(in crate::client) async fn clear_room_timelines() {
    let mut timelines = ROOM_TIMELINES.write().await;
    for (key, entry) in timelines.drain() {
        entry.teardown(&key);
    }
    drop(timelines);
    MainTimelineRetention::lock().clear(current_session());
    crate::client::threads::clear_thread_lists().await;
    crate::client::rooms::clear_locally_read_events().await;
    typing::forget_typing_users();
    identity_warnings::forget_identity_warnings();
    clear_reaction_shortcodes();
    clear_redactions();
    clear_poll_outcomes();
    timeline_snapshot::clear();
}

pub(in crate::client) async fn remove_room_timeline(room_id: &str) {
    MainTimelineRetention::lock().forget(room_id);
    let mut timelines = ROOM_TIMELINES.write().await;
    let mut keys = timelines
        .keys()
        .filter(|key| is_room_timeline_key(room_id, key))
        .cloned()
        .collect::<Vec<_>>();
    keys.extend(
        timeline_snapshot::keys()
            .into_iter()
            .filter(|key| is_room_timeline_key(room_id, key) && !timelines.contains_key(key)),
    );
    for key in &keys {
        tear_down(&mut timelines, key);
    }
}

/// Drops a thread or focused timeline once its view no longer shows it. The
/// room's live main timeline is only released here; it stays alive for the
/// room list until [`MainTimelineRetention`] evicts it.
pub async fn close_timeline(target: TimelineTarget<'_>) {
    if target.is_live_main() {
        let mut retention = MainTimelineRetention::lock();
        let current = current_session();
        retention.close(
            target.room_id,
            issuing_session().unwrap_or(current),
            current,
        );
        drop(retention);
        follow_identity_warnings_while_shown(target.room_id, None);
        return;
    }
    // The view that opened it went away with its session; the next session
    // may have opened the same room since.
    if check_issuing_session().is_err() {
        return;
    }
    tear_down(&mut *ROOM_TIMELINES.write().await, &target.key());
}

/// Identity warnings are followed per chat view rather than per timeline:
/// retained main timelines outlive their view, and other commands build them
/// for rooms nobody looks at.
fn follow_identity_warnings_while_shown(room_id: &str, room: Option<&matrix_sdk::Room>) {
    identity_warnings::follow_while_shown(room_id, room, || {
        MainTimelineRetention::lock().is_shown(room_id)
    });
}

/// Creates the room timeline if needed so that a snapshot is published for
/// synchronous reads from Dart, and subscribes to the room so sliding sync
/// delivers its full recent timeline while it is open.
///
/// Every successful or failed open of a live main timeline must be paired
/// with a [`close_timeline`] once the view goes away.
pub async fn open_room_timeline(target: TimelineTarget<'_>) -> HubResult<()> {
    if target.is_live_main() {
        let mut retention = MainTimelineRetention::lock();
        let current = current_session();
        retention.open(
            target.room_id,
            issuing_session().unwrap_or(current),
            current,
        );
    }
    let room_id = matrix_sdk::ruma::RoomId::parse(target.room_id).ok();
    let live_main_room = match &room_id {
        Some(room_id) if target.is_live_main() => live_room(room_id).await,
        _ => None,
    };
    // Kept until the timeline holds its own, so typing that arrives with the
    // subscription's first sync while the timeline is still being built is
    // not missed.
    let _typing_follower = live_main_room.as_ref().map(typing::follow_room_typing);
    if let Some(room) = &live_main_room {
        follow_identity_warnings_while_shown(target.room_id, Some(room));
    }
    check_issuing_session()?;
    if let Some(room_id) = &room_id {
        subscribe_to_room(room_id).await;
    }
    if !target.is_live_main() {
        return ensure_timeline(target).await.map(|_| ());
    }
    let opened = ensure_timeline(target).await.map(|_| ());
    evict_stale_main_timelines().await;
    opened
}

/// Loads the timeline around `target.focused_event_id` with one `/context`
/// request and publishes its snapshot.
///
/// In a room's main view, an event that belongs to a thread can only be shown
/// in that thread's view. Its root is returned instead, and the already
/// loaded timeline is kept as the thread's focused timeline so the thread view
/// opens it without another request.
pub async fn open_focused_timeline(target: TimelineTarget<'_>) -> HubResult<FocusedTimelineData> {
    let Some(focused_event_id) = target.focused_event_id else {
        return Err(HubError::invalid("No event to focus on"));
    };
    let room_timeline = ensure_timeline(target).await?;
    if target.thread_root_event_id.is_some() || !room_timeline.timeline.is_threaded() {
        return Ok(FocusedTimelineData::default());
    }

    let thread_root_event_id = match OwnedEventId::try_from(focused_event_id) {
        Ok(event_id) => room_timeline
            .timeline
            .item_by_event_id(&event_id)
            .await
            .and_then(|item| item.content().thread_root()),
        Err(_) => None,
    };
    tear_down(&mut *ROOM_TIMELINES.write().await, &target.key());
    let Some(thread_root_event_id) = thread_root_event_id else {
        return Err(HubError::not_found("The event's thread could not be found"));
    };
    let thread_target = TimelineTarget {
        thread_root_event_id: Some(thread_root_event_id.as_str()),
        ..target
    };
    let thread_timeline = rehome_timeline(&room_timeline, thread_target).await;
    ROOM_TIMELINES.write().await.insert(
        thread_target.key(),
        RoomTimelineEntry::Ready(thread_timeline),
    );
    Ok(FocusedTimelineData {
        thread_root_event_id: Some(thread_root_event_id.to_string()),
    })
}

pub(in crate::client) async fn ensure_room_timeline(
    room_id: &str,
) -> HubResult<Arc<RoomTimelineState>> {
    ensure_timeline(TimelineTarget::room(room_id)).await
}

/// The cached timeline of `target`, or a newly built one, bound to the client
/// of the running command's session: a timeline of another session is never
/// handed out, so nothing sent through it can go out as another account.
pub(in crate::client) async fn ensure_timeline(
    target: TimelineTarget<'_>,
) -> HubResult<Arc<RoomTimelineState>> {
    let client = current_client().await?;
    let key = target.key();
    let (creation, cancelled) = {
        let mut timelines = ROOM_TIMELINES.write().await;
        match timelines.get(&key) {
            Some(RoomTimelineEntry::Ready(timeline)) if is_bound_to(timeline, &client) => {
                return Ok(timeline.clone());
            }
            Some(RoomTimelineEntry::Creating(creation))
                if Arc::ptr_eq(&creation.client, &client) =>
            {
                (creation.timeline.clone(), creation.cancelled.clone())
            }
            _ => {
                check_issuing_session()?;
                let cancelled = Arc::new(CancellationToken::new());
                let timeline = create_room_timeline(
                    client.clone(),
                    target.room_id.to_owned(),
                    target.thread_root_event_id.map(str::to_owned),
                    target.focused_event_id.map(str::to_owned),
                    cancelled.clone(),
                )
                .boxed()
                .shared();
                let replaced = timelines.insert(
                    key.clone(),
                    RoomTimelineEntry::Creating(TimelineCreation {
                        client: client.clone(),
                        timeline: timeline.clone(),
                        cancelled: cancelled.clone(),
                    }),
                );
                // The new timeline publishes under the same key.
                if let Some(stale) = replaced {
                    stale.retire();
                }
                (timeline, cancelled)
            }
        }
    };

    let timeline = settle_creation(&key, &client, &cancelled, creation.await).await;
    // A rebuild this command waited for may have outlived the session, which
    // also cancels creations.
    check_issuing_session()?;
    timeline
}

/// Publishes a finished creation under `key` unless something else replaced
/// it meanwhile, in which case that is handed out instead.
pub(super) async fn settle_creation(
    key: &str,
    client: &Arc<Client>,
    cancelled: &Arc<CancellationToken>,
    timeline: HubResult<Arc<RoomTimelineState>>,
) -> HubResult<Arc<RoomTimelineState>> {
    let mut timelines = ROOM_TIMELINES.write().await;
    match timelines.get(key) {
        Some(RoomTimelineEntry::Ready(existing)) if is_bound_to(existing, client) => {
            Ok(existing.clone())
        }
        Some(RoomTimelineEntry::Creating(creation))
            if Arc::ptr_eq(&creation.cancelled, cancelled) =>
        {
            if let Ok(timeline) = &timeline {
                timelines.insert(key.to_owned(), RoomTimelineEntry::Ready(timeline.clone()));
            } else {
                // Nothing to retire, and the snapshot of the timeline a
                // failed rebuild was to replace stays until Dart reopens it.
                timelines.remove(key);
            }
            timeline
        }
        // Torn down while it finished.
        _ if cancelled.is_cancelled() => Err(timeline_closed()),
        _ => timeline,
    }
}

fn is_bound_to(timeline: &RoomTimelineState, client: &Client) -> bool {
    is_same_session(&timeline.timeline.room().client(), client)
}

async fn live_room(room_id: &matrix_sdk::ruma::RoomId) -> Option<matrix_sdk::Room> {
    current_client().await.ok()?.get_room(room_id)
}

async fn create_room_timeline(
    client: Arc<Client>,
    room_id: String,
    thread_root_event_id: Option<String>,
    focused_event_id: Option<String>,
    cancelled: Arc<CancellationToken>,
) -> HubResult<Arc<RoomTimelineState>> {
    let target = TimelineTarget {
        room_id: &room_id,
        thread_root_event_id: thread_root_event_id.as_deref(),
        focused_event_id: focused_event_id.as_deref(),
    };
    // Dropping the build drops its requests, such as a thread's or a focused
    // timeline's first one.
    let built = tokio::select! {
        biased;
        () = cancelled.cancelled() => return Err(timeline_closed()),
        built = build_timeline(&client, target, None) => built?,
    };
    let tracking = Tracking {
        cancelled: Some(cancelled.clone()),
        ..Tracking::default()
    };
    let room_timeline = track_timeline(built, target, tracking).await;
    if cancelled.is_cancelled() {
        return Err(timeline_closed());
    }
    Ok(room_timeline)
}

/// The ready timeline under `key` once it is `timeline`'s, waiting for a
/// creation in progress: a clear the timeline saw before it was published
/// still needs its rebuild.
pub(super) async fn settled_timeline(
    key: &str,
    timeline: &Arc<Timeline>,
    client: &Arc<Client>,
) -> Option<Arc<RoomTimelineState>> {
    loop {
        let creation = match ROOM_TIMELINES.read().await.get(key) {
            Some(RoomTimelineEntry::Ready(current))
                if Arc::ptr_eq(&current.timeline, timeline) && is_bound_to(current, client) =>
            {
                return Some(current.clone());
            }
            Some(RoomTimelineEntry::Creating(creation))
                if Arc::ptr_eq(&creation.client, client) =>
            {
                creation.timeline.clone()
            }
            _ => return None,
        };
        let _ = creation.await;
    }
}

pub(super) async fn is_current_timeline(key: &str, room_timeline: &Arc<RoomTimelineState>) -> bool {
    matches!(
        ROOM_TIMELINES.read().await.get(key),
        Some(RoomTimelineEntry::Ready(current)) if Arc::ptr_eq(current, room_timeline)
    )
}

/// Whether another timeline took over from `room_timeline` under `key`, or is
/// being built to, as opposed to it still being there or having been closed.
pub(super) async fn is_replaced_timeline(
    key: &str,
    room_timeline: &Arc<RoomTimelineState>,
) -> bool {
    match ROOM_TIMELINES.read().await.get(key) {
        Some(RoomTimelineEntry::Ready(current)) => !Arc::ptr_eq(current, room_timeline),
        Some(RoomTimelineEntry::Creating(_)) => true,
        None => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What a failed rebuild leaves: a snapshot without a registry entry.
    #[tokio::test]
    async fn closing_or_leaving_removes_a_snapshot_without_a_timeline() {
        let publish = |key: &str| {
            timeline_snapshot::SnapshotItems::from_messages(&[]).publish(
                key,
                &CancellationToken::new(),
                false,
            );
        };
        let thread_key = "!orphaned:localhost|$thread";
        publish(thread_key);
        tear_down(&mut HashMap::new(), thread_key);
        assert!(timeline_snapshot::current(thread_key).is_none());

        let room_id = "!left-orphaned:localhost";
        publish(room_id);
        remove_room_timeline(room_id).await;
        assert!(timeline_snapshot::current(room_id).is_none());
    }

    /// A timeline left behind by the previous account, e.g. one whose
    /// creation finished after the switch cleared the cache.
    #[tokio::test]
    async fn a_cached_timeline_of_another_session_is_never_handed_out() {
        use crate::client::{
            session::{MAIN_SESSION_TESTS, replace_client_for_tests},
            test_homeserver::{RECORDED_ROOM_ID, recorded_client},
            timeline::track_live_timeline_for_test,
        };
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (previous, _) = recorded_client("PREVIOUS").await;
        let (next, _) = recorded_client("NEXT").await;
        let next = Arc::new(next);
        let room_id = match matrix_sdk::ruma::RoomId::parse(RECORDED_ROOM_ID) {
            Ok(room_id) => room_id,
            Err(error) => panic!("invalid room id: {error:?}"),
        };
        let Some(room) = previous.get_room(&room_id) else {
            panic!("the synced room is missing");
        };
        let left_behind = track_live_timeline_for_test(&room).await;
        ROOM_TIMELINES.write().await.insert(
            RECORDED_ROOM_ID.to_owned(),
            RoomTimelineEntry::Ready(left_behind),
        );
        replace_client_for_tests(Some(next.clone())).await;

        let handed_out = ensure_room_timeline(RECORDED_ROOM_ID).await;

        remove_room_timeline(RECORDED_ROOM_ID).await;
        replace_client_for_tests(None).await;
        let Ok(handed_out) = handed_out else {
            panic!("no timeline was handed out");
        };
        assert!(is_bound_to(&handed_out, &next));
        assert!(!is_bound_to(&handed_out, &previous));
    }
}
