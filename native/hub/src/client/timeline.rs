//! Room timeline lifecycle, subscriptions, incremental diffs, decryption, and pagination.

use super::{
    backwards_pagination::BackwardsPagination,
    handled_events::HandledEvents,
    pinned_messages::{self, pinned_event_id_set},
    reaction_shortcodes::{
        clear_reaction_shortcodes, resolve_reaction_shortcodes, subscribe_to_resolved_shortcodes,
    },
    redactions::{clear_redactions, resolve_redactions},
    rooms::{push_room_list_update, push_room_summary_update},
    send_queue::{is_send_queue_paused, subscribe_to_send_queue_pause_changes},
    session::{
        check_issuing_session, current_client, current_session, is_same_session, issuing_session,
    },
    sync::{subscribe_to_room, subscribe_to_sync_recoveries},
    timeline_projection::{
        PollResultData, RoomMessagePermissions, poll_results_from_timeline_items,
        room_message_permissions, timeline_item_is_poll_related, timeline_item_is_visible_message,
        timeline_item_to_chat_message,
    },
    timeline_snapshot::{self, MessageListDiff, SnapshotItems},
    typing,
};
use crate::dto::{
    ChatMessageData, ChatReplyDetailsData, FocusedTimelineData, RoomKeyDownloadData,
    RoomKeyDownloadStatus,
};
use crate::error::{ErrorCode, HubError, HubResult};
use eyeball_im::VectorDiff;
use futures_util::{
    StreamExt,
    future::{BoxFuture, FutureExt, Shared},
    stream::{self, BoxStream},
};
use matrix_sdk::{
    Client, Room,
    event_cache::RoomEventCacheUpdate,
    ruma::{OwnedEventId, UserId, api::error::ErrorKind},
};
use matrix_sdk_ui::timeline::{
    Timeline, TimelineEventFocusThreadMode, TimelineFocus, TimelineItem,
    TimelineReadReceiptTracking, TimelineUniqueId,
};
use once_cell::sync::Lazy;
use std::{
    collections::{BTreeSet, HashMap, HashSet, VecDeque},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};
use tokio::{
    spawn,
    sync::{RwLock, broadcast::error::RecvError, mpsc, oneshot},
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;

/// Keyed by [`TimelineTarget::key`], so a room's main timeline, its open
/// thread timelines and any focused timelines live side by side.
static ROOM_TIMELINES: Lazy<RwLock<HashMap<String, RoomTimelineEntry>>> =
    Lazy::new(|| RwLock::new(HashMap::new()));
static MAIN_TIMELINE_RETENTION: Lazy<Mutex<MainTimelineRetention>> =
    Lazy::new(|| Mutex::new(MainTimelineRetention::default()));
/// Closed rooms whose main timeline is kept, see [`MainTimelineRetention`].
const MAX_RETAINED_MAIN_TIMELINES: usize = 10;
const THREAD_KEY_SEPARATOR: &str = "|thread|";
const FOCUS_KEY_SEPARATOR: &str = "|focus|";
/// Events loaded on each side of a focused event. Element X uses the same
/// amount; it fills a screen in both directions with a single `/context`.
const FOCUSED_TIMELINE_CONTEXT_EVENTS: u16 = 20;

/// Selects a room's main timeline or the timeline of one of its threads,
/// either following the live end or, with `focused_event_id`, loaded around
/// that event.
#[derive(Clone, Copy)]
pub struct TimelineTarget<'a> {
    pub room_id: &'a str,
    pub thread_root_event_id: Option<&'a str>,
    /// Focused timelines are fetched with `/context`, a single request no
    /// matter how old the event is, and paginate in both directions. They
    /// don't receive sync updates, so Dart switches back to the live timeline
    /// once it has paginated forwards to the end.
    pub focused_event_id: Option<&'a str>,
}

impl<'a> TimelineTarget<'a> {
    pub fn room(room_id: &'a str) -> Self {
        Self {
            room_id,
            thread_root_event_id: None,
            focused_event_id: None,
        }
    }

    pub fn thread(room_id: &'a str, thread_root_event_id: &'a str) -> Self {
        Self {
            room_id,
            thread_root_event_id: Some(thread_root_event_id),
            focused_event_id: None,
        }
    }

    fn is_live_main(&self) -> bool {
        self.thread_root_event_id.is_none() && self.focused_event_id.is_none()
    }

    /// Also identifies the published snapshot and the `timeline_changed`
    /// events, which is how Dart tells the timelines apart. Mirrored by
    /// `NativeTimeline` on the Dart side.
    pub(super) fn key(&self) -> String {
        let mut key = self.room_id.to_owned();
        if let Some(root) = self.thread_root_event_id {
            key.push_str(THREAD_KEY_SEPARATOR);
            key.push_str(root);
        }
        if let Some(event_id) = self.focused_event_id {
            key.push_str(FOCUS_KEY_SEPARATOR);
            key.push_str(event_id);
        }
        key
    }

    fn focus(&self) -> HubResult<TimelineFocus> {
        let parse_event_id = |event_id: &str| {
            OwnedEventId::try_from(event_id)
                .map_err(|error| HubError::sdk("Invalid event id", &error))
        };
        Ok(match (self.focused_event_id, self.thread_root_event_id) {
            (Some(target), thread_root) => TimelineFocus::Event {
                target: parse_event_id(target)?,
                num_context_events: FOCUSED_TIMELINE_CONTEXT_EVENTS,
                // Inside a thread view the focused timeline must stay on that
                // thread. In the room view an in-thread target is detected
                // and handed over to its thread view instead, see
                // `open_focused_timeline`.
                thread_mode: if thread_root.is_some() {
                    TimelineEventFocusThreadMode::ForceThread
                } else {
                    TimelineEventFocusThreadMode::Automatic {
                        hide_threaded_events: true,
                    }
                },
            },
            // In-thread replies are only shown in their thread's own
            // timeline, with a summary on the root in the main one, as in
            // Element.
            (None, Some(root)) => TimelineFocus::Thread {
                root_event_id: parse_event_id(root)?,
            },
            (None, None) => TimelineFocus::Live {
                hide_threaded_events: true,
            },
        })
    }
}

fn is_main_timeline_key(key: &str) -> bool {
    !key.contains(THREAD_KEY_SEPARATOR) && !key.contains(FOCUS_KEY_SEPARATOR)
}

/// Main timelines outlive their chat view so the room list keeps exact
/// previews and reopening a room is instant, but each one holds its whole
/// backfilled history. Only rooms shown in a chat view and the most recently
/// opened ones keep theirs; the room list falls back to `room.latest_event()`
/// for the rest.
#[derive(Default)]
struct MainTimelineRetention {
    /// The session generation `recent` and `open_views` belong to.
    session: u64,
    /// Most recently opened first.
    recent: VecDeque<String>,
    /// Opens minus closes of chat views per room. Each command runs as its own
    /// task, so a view's close can overtake its open; the balance then dips
    /// below zero until the open arrives instead of leaking the open. Views
    /// of a replaced session never get their opens and closes counted
    /// against the next session's: commands issued in another session than
    /// the current one are ignored, so stale commands cannot leave a balance
    /// behind that no close will ever settle.
    open_views: HashMap<String, i64>,
}

impl MainTimelineRetention {
    fn lock() -> std::sync::MutexGuard<'static, Self> {
        MAIN_TIMELINE_RETENTION
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Opens and closes are counted only if issued in the `current`
    /// session, read while holding the lock so a session switch cannot slip
    /// in between the check and the count.
    fn open(&mut self, room_id: &str, issued_in: u64, current: u64) {
        if !self.counts_views_of(issued_in, current) {
            return;
        }
        self.adjust_open_views(room_id, 1);
        self.recent.retain(|recent| recent != room_id);
        self.recent.push_front(room_id.to_owned());
        self.recent.truncate(MAX_RETAINED_MAIN_TIMELINES);
    }

    fn close(&mut self, room_id: &str, issued_in: u64, current: u64) {
        if self.counts_views_of(issued_in, current) {
            self.adjust_open_views(room_id, -1);
        }
    }

    /// Session teardown clears the timelines before the next session is
    /// installed, so whatever is counted in between is reset here once the
    /// first view of the next session arrives.
    fn counts_views_of(&mut self, issued_in: u64, current: u64) -> bool {
        if issued_in != current {
            return false;
        }
        if self.session != current {
            self.clear(current);
        }
        true
    }

    fn adjust_open_views(&mut self, room_id: &str, delta: i64) {
        let balance = self.open_views.entry(room_id.to_owned()).or_default();
        *balance += delta;
        if *balance == 0 {
            self.open_views.remove(room_id);
        }
    }

    fn is_shown(&self, room_id: &str) -> bool {
        self.open_views
            .get(room_id)
            .is_some_and(|balance| *balance > 0)
    }

    fn forget(&mut self, room_id: &str) {
        self.recent.retain(|recent| recent != room_id);
    }

    /// Drops the balances too: the old session's views can no longer settle
    /// them, since their closes are ignored once the session is replaced.
    fn clear(&mut self, session: u64) {
        *self = Self {
            session,
            ..Self::default()
        };
    }

    /// Main timeline keys among `keys` that are neither shown nor recent.
    /// Timelines that other commands created for rooms never opened, e.g.
    /// to send a read receipt from the room list, are evictable right away.
    fn evictable<'a>(&self, keys: impl Iterator<Item = &'a String>) -> Vec<String> {
        keys.filter(|key| {
            is_main_timeline_key(key) && !self.is_shown(key) && !self.recent.contains(key)
        })
        .cloned()
        .collect()
    }
}

async fn evict_stale_main_timelines() {
    let evicted = {
        let mut timelines = ROOM_TIMELINES.write().await;
        let keys = MainTimelineRetention::lock().evictable(timelines.keys());
        let mut evicted = Vec::new();
        for key in keys {
            // Timelines still being created are left to finish; the next
            // open evicts them if they are still stale.
            if matches!(timelines.get(&key), Some(RoomTimelineEntry::Ready(_)))
                && let Some(RoomTimelineEntry::Ready(timeline)) = timelines.remove(&key)
            {
                timeline.abort_subscriptions();
                evicted.push(key);
            }
        }
        evicted
    };
    for key in evicted {
        timeline_snapshot::remove(&key);
    }
}

fn is_room_timeline_key(room_id: &str, key: &str) -> bool {
    key.strip_prefix(room_id)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with('|'))
}
static IS_RETRYING_TIMELINE_DECRYPTION: AtomicBool = AtomicBool::new(false);

pub(super) struct RoomTimelineState {
    pub(super) timeline: Arc<Timeline>,
    handled_events: Arc<HandledEvents>,
    /// Cancelled once the timeline is dropped from the registry, or once the
    /// creation it came from is: ends the work it started, such as shortcode
    /// lookups and loading carried history back.
    closed: CancellationToken,
    pub(super) messages: Arc<RwLock<Vec<ChatMessageData>>>,
    unable_to_decrypt_session_ids: Arc<RwLock<Vec<String>>>,
    is_downloading_room_keys: AtomicBool,
    pub(super) backwards_pagination: BackwardsPagination,
    /// Set on live thread timelines, whose history comes from the thread's
    /// own pagination.
    live_thread_root_event_id: Option<OwnedEventId>,
    carried: Arc<CarriedHistory>,
    projection_flushes: mpsc::UnboundedSender<oneshot::Sender<Option<TimelineUniqueId>>>,
    /// Live timelines are always at the end; only focused ones paginate
    /// forwards.
    reached_end: AtomicBool,
    is_paginating_forwards: AtomicBool,
    pub(super) pinned_messages: pinned_messages::PinnedMessagesCache,
    subscription: JoinHandle<()>,
    /// Only the main timeline tracks the pins; they belong to the room.
    pinned_messages_subscription: Option<JoinHandle<()>>,
    /// Typing is room-wide too, so only the main timeline follows it.
    typing_follower: std::sync::Mutex<Option<Arc<typing::TypingFollower>>>,
}

impl RoomTimelineState {
    /// Waits until `messages` reflects every timeline change the SDK has
    /// already published, e.g. right after a pagination. Returns the first
    /// timeline item the projection shows, which tells how many older items
    /// the SDK still holds back.
    pub(super) async fn flush_projection(&self) -> Option<TimelineUniqueId> {
        let (flushed, done) = oneshot::channel();
        if self.projection_flushes.send(flushed).is_err() {
            return None;
        }
        done.await.ok().flatten()
    }

    fn abort_subscriptions(&self) {
        self.closed.cancel();
        self.subscription.abort();
        if let Some(pinned_messages_subscription) = &self.pinned_messages_subscription {
            pinned_messages_subscription.abort();
        }
        // Released rather than aborted: a rebuilt timeline or an open in
        // progress may share the follower.
        self.typing_follower
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
    }
}

impl Drop for RoomTimelineState {
    fn drop(&mut self) {
        self.abort_subscriptions();
    }
}

enum RoomTimelineEntry {
    Ready(Arc<RoomTimelineState>),
    Creating(TimelineCreation),
}

struct TimelineCreation {
    client: Arc<Client>,
    timeline: Shared<BoxFuture<'static, HubResult<Arc<RoomTimelineState>>>>,
    /// Set once the session that started the creation ended; a cancelled
    /// creation publishes nothing. Also tells this creation apart from a
    /// later one under the same key.
    cancelled: Arc<CancellationToken>,
}

impl TimelineCreation {
    fn cancel(&self) {
        self.cancelled.cancel();
    }
}

fn is_cancelled(cancelled: Option<&CancellationToken>) -> bool {
    cancelled.is_some_and(CancellationToken::is_cancelled)
}

fn timeline_session_ended() -> HubError {
    HubError::new(
        ErrorCode::SessionEnded,
        "The session the timeline was opened in has ended",
    )
}

pub(super) async fn cached_last_message(room_id: &str) -> Option<ChatMessageData> {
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

pub(super) async fn cached_latest_event_id(room_id: &str) -> Option<OwnedEventId> {
    let timeline = {
        let timelines = ROOM_TIMELINES.read().await;
        match timelines.get(room_id) {
            Some(RoomTimelineEntry::Ready(timeline)) => Some(timeline.clone()),
            _ => None,
        }
    }?;
    timeline.timeline.latest_event_id().await
}

pub(super) async fn clear_room_timelines() {
    let mut timelines = ROOM_TIMELINES.write().await;
    for (_, entry) in timelines.drain() {
        match entry {
            RoomTimelineEntry::Ready(timeline) => timeline.abort_subscriptions(),
            RoomTimelineEntry::Creating(creation) => creation.cancel(),
        }
    }
    drop(timelines);
    MainTimelineRetention::lock().clear(current_session());
    super::threads::clear_thread_lists().await;
    super::rooms::clear_locally_read_events().await;
    typing::forget_typing_users();
    clear_reaction_shortcodes();
    clear_redactions();
    timeline_snapshot::clear();
}

pub(super) async fn remove_room_timeline(room_id: &str) {
    MainTimelineRetention::lock().forget(room_id);
    let removed_keys = {
        let mut timelines = ROOM_TIMELINES.write().await;
        let keys = timelines
            .keys()
            .filter(|key| is_room_timeline_key(room_id, key))
            .cloned()
            .collect::<Vec<_>>();
        for key in &keys {
            if let Some(RoomTimelineEntry::Ready(timeline)) = timelines.remove(key) {
                timeline.abort_subscriptions();
            }
        }
        keys
    };
    timeline_snapshot::remove(room_id);
    for key in removed_keys {
        timeline_snapshot::remove(&key);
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
        return;
    }
    // The view that opened it went away with its session; the next session
    // may have opened the same room since.
    if check_issuing_session().is_err() {
        return;
    }
    let key = target.key();
    let entry = ROOM_TIMELINES.write().await.remove(&key);
    if let Some(RoomTimelineEntry::Ready(timeline)) = entry {
        timeline.abort_subscriptions();
    }
    timeline_snapshot::remove(&key);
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
    // Kept until the timeline holds its own, so typing that arrives with the
    // subscription's first sync while the timeline is still being built is
    // not missed.
    let _typing_follower = match &room_id {
        Some(room_id) if target.is_live_main() => live_room(room_id)
            .await
            .map(|room| typing::follow_room_typing(&room)),
        _ => None,
    };
    check_issuing_session()?;
    if let Some(room_id) = &room_id {
        subscribe_to_room(room_id).await;
    }
    if !target.is_live_main() {
        return try_ensure_timeline(target).await.map(|_| ());
    }
    let opened = try_ensure_timeline(target).await.map(|_| ());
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
    let room_timeline = try_ensure_timeline(target).await?;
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
    let key = target.key();
    if let Some(RoomTimelineEntry::Ready(timeline)) = ROOM_TIMELINES.write().await.remove(&key) {
        timeline.abort_subscriptions();
    }
    timeline_snapshot::remove(&key);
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

pub(super) async fn ensure_room_timeline(room_id: &str) -> Option<Arc<RoomTimelineState>> {
    ensure_timeline(TimelineTarget::room(room_id)).await
}

pub(super) async fn ensure_timeline(target: TimelineTarget<'_>) -> Option<Arc<RoomTimelineState>> {
    try_ensure_timeline(target).await.ok()
}

/// The cached timeline of `target`, or a newly built one, bound to the client
/// of the running command's session: a timeline of another session is never
/// handed out, so nothing sent through it can go out as another account.
pub(super) async fn try_ensure_timeline(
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
                match replaced {
                    Some(RoomTimelineEntry::Ready(stale)) => stale.abort_subscriptions(),
                    Some(RoomTimelineEntry::Creating(stale)) => stale.cancel(),
                    None => {}
                }
                (timeline, cancelled)
            }
        }
    };

    let timeline = settle_creation(&key, &client, &cancelled, creation.await).await?;
    // A rebuild this command waited for may have outlived the session.
    check_issuing_session()?;
    Ok(timeline)
}

/// Publishes a finished creation under `key` unless something else replaced
/// it meanwhile, in which case that is handed out instead.
async fn settle_creation(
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
                timelines.remove(key);
            }
            timeline
        }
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
    let built = build_timeline(&client, target, None).await?;
    let tracking = Tracking {
        cancelled: Some(cancelled.clone()),
        ..Tracking::default()
    };
    let room_timeline = track_timeline(built, target, tracking).await;
    if cancelled.is_cancelled() {
        return Err(timeline_session_ended());
    }
    Ok(room_timeline)
}

/// An SDK timeline with what its event filter saw.
struct BuiltTimeline {
    timeline: Arc<Timeline>,
    handled_events: Arc<HandledEvents>,
}

impl BuiltTimeline {
    async fn build(
        builder: matrix_sdk_ui::timeline::TimelineBuilder,
    ) -> Result<Self, matrix_sdk_ui::timeline::Error> {
        let handled_events = Arc::new(HandledEvents::default());
        let timeline = builder
            .event_filter(handled_events.filter())
            .build()
            .await?;
        Ok(Self {
            timeline: Arc::new(timeline),
            handled_events,
        })
    }
}

async fn build_timeline(
    client: &Client,
    target: TimelineTarget<'_>,
    internal_id_prefix: Option<String>,
) -> HubResult<BuiltTimeline> {
    let room_id = matrix_sdk::ruma::RoomId::parse(target.room_id)
        .map_err(|error| HubError::sdk("Invalid room id", &error))?;
    let room = client
        .get_room(&room_id)
        .ok_or_else(|| HubError::not_found("Room not found"))?;
    let mut builder = matrix_sdk_ui::timeline::RoomExt::timeline_builder(&room)
        .with_focus(target.focus()?)
        .track_read_marker_and_receipts(TimelineReadReceiptTracking::MessageLikeEvents);
    if let Some(prefix) = internal_id_prefix {
        builder = builder.with_internal_id_prefix(prefix);
    }
    BuiltTimeline::build(builder)
        .await
        .map_err(|error| HubError::sdk("Could not load the timeline", &error))
}

#[cfg(test)]
pub(super) async fn track_live_timeline_for_test(
    room: &matrix_sdk::Room,
) -> Arc<RoomTimelineState> {
    let built = match BuiltTimeline::build(matrix_sdk_ui::timeline::RoomExt::timeline_builder(room))
        .await
    {
        Ok(built) => built,
        Err(error) => panic!("building the timeline failed: {error:?}"),
    };
    track_timeline(
        built,
        TimelineTarget::room(room.room_id().as_str()),
        Tracking::default(),
    )
    .await
}

/// Gives an already built timeline a new identity, e.g. a focused timeline
/// that turned out to show a thread.
async fn rehome_timeline(
    room_timeline: &RoomTimelineState,
    target: TimelineTarget<'_>,
) -> Arc<RoomTimelineState> {
    let built = BuiltTimeline {
        timeline: room_timeline.timeline.clone(),
        handled_events: room_timeline.handled_events.clone(),
    };
    let state = track_timeline(built, target, Tracking::default()).await;
    if room_timeline.backwards_pagination.reached_start() {
        state.backwards_pagination.mark_reached_start();
    }
    state.reached_end.store(
        room_timeline.reached_end.load(Ordering::Acquire),
        Ordering::Release,
    );
    state
}

/// Message ids a rebuilt timeline takes over from the one it replaces, so Dart
/// sees the messages it already shows, with their layout and scroll position,
/// rather than new ones. The rebuilt timeline's own ids carry a prefix of
/// their own and cannot collide with these.
#[derive(Default)]
struct InheritedMessageIds {
    by_event_id: HashMap<String, String>,
    by_transaction_id: HashMap<String, String>,
}

impl InheritedMessageIds {
    fn of(messages: &[ChatMessageData]) -> Self {
        let mut inherited = Self::default();
        for message in messages {
            if let Some(event_id) = &message.event_id {
                inherited
                    .by_event_id
                    .insert(event_id.clone(), message.id.clone());
            }
            if let Some(transaction_id) = &message.transaction_id {
                inherited
                    .by_transaction_id
                    .insert(transaction_id.clone(), message.id.clone());
            }
        }
        inherited
    }

    fn is_empty(&self) -> bool {
        self.by_event_id.is_empty() && self.by_transaction_id.is_empty()
    }

    fn apply(&self, mut message: ChatMessageData) -> ChatMessageData {
        let inherited = message
            .event_id
            .as_ref()
            .and_then(|event_id| self.by_event_id.get(event_id))
            .or_else(|| {
                message
                    .transaction_id
                    .as_ref()
                    .and_then(|transaction_id| self.by_transaction_id.get(transaction_id))
            });
        if let Some(id) = inherited {
            message.id.clone_from(id);
        }
        message
    }
}

/// How [`track_timeline`] takes over from what came before it.
#[derive(Default)]
struct Tracking {
    inherited_ids: InheritedMessageIds,
    carried: CarriedHistory,
    /// Event cache clears followed since before the timeline was built, so
    /// none slips by between building and tracking it.
    clears: Option<BoxStream<'static, ()>>,
    /// Publishes no snapshot once set.
    cancelled: Option<Arc<CancellationToken>>,
    /// Takes over from another instance under the same key.
    replaces: bool,
}

/// History a rebuilt timeline shows ahead of its own items. The cleared event
/// cache it was built from only holds its last chunk, and dropping what the
/// stale timeline showed would cost Dart the scroll position and the history
/// the user paginated through. Carried messages stay until the timeline
/// paginates back to them (or past them) itself; once none is left, the
/// carried history is released for good.
#[derive(Default)]
struct CarriedHistory {
    messages: Mutex<Option<Vec<ChatMessageData>>>,
    /// The carried history goes back to the start of the room (or thread).
    reaches_start: bool,
}

impl CarriedHistory {
    /// Local echoes are left out: the send queue hands them to the rebuilt
    /// timeline itself.
    fn of(shown: Vec<ChatMessageData>, reaches_start: bool) -> Self {
        let messages = shown
            .into_iter()
            .filter(|message| message.event_id.is_some())
            .map(awaiting_timeline_reply_details)
            .collect::<Vec<_>>();
        Self {
            messages: Mutex::new((!messages.is_empty()).then_some(messages)),
            reaches_start,
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Option<Vec<ChatMessageData>>> {
        self.messages
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn is_carrying(&self) -> bool {
        self.lock().is_some()
    }

    fn release(&self) {
        self.lock().take();
    }

    /// The carried messages to show ahead of the timeline's own `messages`:
    /// those older than the oldest of `messages` that was carried too, or all
    /// of them if the timeline holds none of the carried ones yet, as when
    /// everything it holds is newer.
    fn prefix(&self, messages: &[ChatMessageData]) -> Vec<ChatMessageData> {
        let mut carried = self.lock();
        let Some(carried_messages) = carried.as_ref() else {
            return Vec::new();
        };
        let carried_positions = carried_messages
            .iter()
            .enumerate()
            .filter_map(|(position, message)| Some((message.event_id.as_deref()?, position)))
            .collect::<HashMap<_, _>>();
        let own_event_ids = messages
            .iter()
            .filter_map(|message| message.event_id.as_deref())
            .collect::<HashSet<_>>();
        let end = messages
            .iter()
            .find_map(|message| carried_positions.get(message.event_id.as_deref()?).copied())
            .unwrap_or(carried_messages.len());
        let prefix = carried_messages[..end]
            .iter()
            .filter(|message| {
                message
                    .event_id
                    .as_deref()
                    .is_some_and(|event_id| !own_event_ids.contains(event_id))
            })
            .cloned()
            .collect::<Vec<_>>();
        if prefix.is_empty() {
            *carried = None;
        }
        prefix
    }
}

/// The SDK can only fetch what a reply quotes once its timeline holds the
/// reply, and a fetch the replaced timeline had under way is lost with it.
fn awaiting_timeline_reply_details(mut message: ChatMessageData) -> ChatMessageData {
    if matches!(
        message.reply_details,
        Some(ChatReplyDetailsData::Unavailable | ChatReplyDetailsData::Pending)
    ) {
        message.reply_details = Some(ChatReplyDetailsData::AwaitingTimeline);
    }
    message
}

fn shown_messages(
    prefix: &[ChatMessageData],
    messages: &[ChatMessageData],
) -> Vec<ChatMessageData> {
    prefix.iter().chain(messages).cloned().collect()
}

/// Brings the snapshot, which shows `prefix` ahead of the timeline's own
/// `messages`, up to date with `diffs` of those. Returns whether it changed.
fn update_snapshot(
    snapshot_items: &mut SnapshotItems,
    carried: &CarriedHistory,
    prefix: &mut Vec<ChatMessageData>,
    messages: &[ChatMessageData],
    diffs: &[MessageListDiff],
) -> bool {
    let next_prefix = carried.prefix(messages);
    let resets = diffs
        .iter()
        .any(|diff| matches!(diff, MessageListDiff::Reset(_)));
    if next_prefix != *prefix || (resets && !prefix.is_empty()) {
        *prefix = next_prefix;
        snapshot_items.reset(&shown_messages(prefix, messages));
        return true;
    }
    for diff in diffs {
        snapshot_items.apply(prefix.len(), diff);
    }
    !diffs.is_empty()
}

/// Mirrors the timeline into `ChatMessageData` and publishes it as the
/// snapshot of `target`'s key whenever it changes.
async fn track_timeline(
    built: BuiltTimeline,
    target: TimelineTarget<'_>,
    tracking: Tracking,
) -> Arc<RoomTimelineState> {
    let BuiltTimeline {
        timeline,
        handled_events,
    } = built;
    let Tracking {
        inherited_ids,
        carried,
        clears,
        cancelled,
        replaces,
    } = tracking;
    let closed = cancelled
        .as_deref()
        .map_or_else(CancellationToken::new, CancellationToken::child_token);
    let carried = Arc::new(carried);
    let room = timeline.room().clone();
    let room_id = target.room_id.to_owned();
    let key = target.key();
    let is_live_main = target.is_live_main();
    let (initial_items, mut timeline_stream) = timeline.subscribe().await;
    let mut room_info_stream = room.subscribe_info();
    let mut send_queue_pause_changes = subscribe_to_send_queue_pause_changes();
    let mut event_cache_clears = match clears {
        Some(clears) => clears,
        None => subscribe_to_event_cache_clears(&room, target).await,
    };
    let mut items = initial_items.into_iter().collect::<Vec<_>>();
    let mut permissions = room_message_permissions(&room).await;
    let mut pinned_event_ids = pinned_event_id_set(&room);
    let mut send_queue_paused = is_send_queue_paused(&room);
    let own_user_id = room.own_user_id().to_owned();
    let mut resolved_shortcodes = subscribe_to_resolved_shortcodes(room.room_id());
    resolve_reaction_shortcodes(&room, items.iter().map(AsRef::as_ref), &closed);
    resolve_redactions(&room, items.iter().map(AsRef::as_ref)).await;
    let initial_messages = timeline_items_to_chat_messages(
        &items,
        &MessageProjection {
            permissions,
            own_user_id: &own_user_id,
            pinned_event_ids: &pinned_event_ids,
            send_queue_paused,
            inherited_ids: &inherited_ids,
        },
    );
    let mut prefix = carried.prefix(&initial_messages);
    let initial_shown = shown_messages(&prefix, &initial_messages);
    let mut snapshot_items = if inherited_ids.is_empty() {
        SnapshotItems::from_messages(&initial_shown)
    } else {
        SnapshotItems::continuing(&key, &initial_shown)
    };
    if !is_cancelled(cancelled.as_deref()) {
        if replaces {
            crate::ffi::events::timeline_replaced(&key);
        }
        snapshot_items.publish(&key);
    }
    let messages = Arc::new(RwLock::new(initial_messages));
    let unable_to_decrypt_session_ids = Arc::new(RwLock::new(
        timeline_items_to_unable_to_decrypt_session_ids(&items),
    ));
    let stream_messages = messages.clone();
    let stream_unable_to_decrypt_session_ids = unable_to_decrypt_session_ids.clone();
    let stream_room = room.clone();
    let stream_room_id = room_id.clone();
    let stream_key = key.clone();
    let stream_own_user_id = own_user_id.clone();
    let (projection_flushes, mut flush_requests) =
        mpsc::unbounded_channel::<oneshot::Sender<Option<TimelineUniqueId>>>();
    let stream_thread_root_event_id = target.thread_root_event_id.map(str::to_owned);
    let stream_timeline = timeline.clone();
    let stream_carried = carried.clone();
    let stream_closed = closed.clone();

    let subscription = spawn(async move {
        let mut shortcodes_resolved = false;
        loop {
            let diffs = tokio::select! {
                // Biased so a flush is answered only once every diff that is
                // already waiting has been applied, and so a clear is seen
                // before the diffs the timeline derives from it.
                biased;
                Some(()) = event_cache_clears.next() => {
                    let shown = shown_messages(&prefix, &stream_messages.read().await);
                    spawn(rebuild_live_timeline(
                        stream_room_id.clone(),
                        stream_thread_root_event_id.clone(),
                        stream_timeline.clone(),
                        shown,
                    ));
                    // Dart keeps the history shown so far until the rebuilt
                    // timeline replaces it, instead of the cleared cache.
                    break;
                }
                diffs = timeline_stream.next() => match diffs {
                    Some(diffs) => diffs,
                    None => break,
                },
                room_info = room_info_stream.next() => {
                    if room_info.is_none() {
                        break;
                    }
                    Vec::new()
                }
                pause_change = send_queue_pause_changes.changed() => {
                    if pause_change.is_err() {
                        break;
                    }
                    Vec::new()
                }
                resolved = resolved_shortcodes.changed() => {
                    if resolved.is_err() {
                        break;
                    }
                    shortcodes_resolved = true;
                    Vec::new()
                }
                Some(flushed) = flush_requests.recv() => {
                    // A pagination flushes, and may have loaded what carried
                    // messages stood in for without changing the shown ones.
                    let changed = update_snapshot(
                        &mut snapshot_items,
                        &stream_carried,
                        &mut prefix,
                        &stream_messages.read().await,
                        &[],
                    );
                    if changed && !is_cancelled(cancelled.as_deref()) {
                        snapshot_items.publish(&stream_key);
                    }
                    let _ = flushed.send(items.first().map(|item| item.unique_id().clone()));
                    continue;
                }
            };
            // Pins, power levels and a paused send queue change flags on
            // messages the diffs don't touch, so those are re-projected as a
            // whole.
            let next_permissions = room_message_permissions(&stream_room).await;
            let next_pinned_event_ids = pinned_event_id_set(&stream_room);
            let next_send_queue_paused = is_send_queue_paused(&stream_room);
            // A redaction the event cache had not applied yet when its message
            // was projected is named only now, so the shown message changes
            // without a diff.
            let resolved_redactions = resolve_redactions(
                &stream_room,
                items
                    .iter()
                    .map(AsRef::as_ref)
                    .chain(timeline_diff_items(&diffs)),
            )
            .await;
            let needs_reprojection = std::mem::take(&mut shortcodes_resolved)
                || next_permissions != permissions
                || next_pinned_event_ids != pinned_event_ids
                || next_send_queue_paused != send_queue_paused
                || items.iter().any(|item| {
                    item.as_event()
                        .and_then(|event| event.event_id())
                        .is_some_and(|event_id| resolved_redactions.contains(event_id))
                });
            permissions = next_permissions;
            pinned_event_ids = next_pinned_event_ids;
            send_queue_paused = next_send_queue_paused;
            if diffs.is_empty() && !needs_reprojection {
                continue;
            }
            resolve_reaction_shortcodes(&stream_room, timeline_diff_items(&diffs), &stream_closed);
            let snapshot_changed = {
                let mut messages = stream_messages.write().await;
                let projection = MessageProjection {
                    permissions,
                    own_user_id: &stream_own_user_id,
                    pinned_event_ids: &pinned_event_ids,
                    send_queue_paused,
                    inherited_ids: &inherited_ids,
                };
                let mut message_diffs =
                    apply_timeline_diffs(&mut items, &mut messages, diffs, &projection);
                if needs_reprojection {
                    let reprojected = timeline_items_to_chat_messages(&items, &projection);
                    if reprojected != *messages {
                        *messages = reprojected.clone();
                        message_diffs = vec![MessageListDiff::Reset(reprojected)];
                    }
                }
                update_snapshot(
                    &mut snapshot_items,
                    &stream_carried,
                    &mut prefix,
                    &messages,
                    &message_diffs,
                )
            };
            {
                let mut unable_to_decrypt_session_ids =
                    stream_unable_to_decrypt_session_ids.write().await;
                *unable_to_decrypt_session_ids =
                    timeline_items_to_unable_to_decrypt_session_ids(&items);
            }

            if snapshot_changed && !is_cancelled(cancelled.as_deref()) {
                snapshot_items.publish(&stream_key);
            }

            if is_live_main {
                push_room_summary_update(&stream_room_id).await;
            }
        }
    });

    let has_unable_to_decrypt_messages = !unable_to_decrypt_session_ids.read().await.is_empty();
    let pinned_messages = pinned_messages::PinnedMessagesCache::default();
    let pinned_messages_subscription = is_live_main.then(|| {
        pinned_messages::spawn_pinned_messages_task(
            room.clone(),
            messages.clone(),
            pinned_messages.clone(),
        )
    });
    let typing_follower = is_live_main.then(|| typing::follow_room_typing(&room));
    let room_timeline = Arc::new(RoomTimelineState {
        timeline,
        handled_events,
        closed,
        messages,
        unable_to_decrypt_session_ids,
        is_downloading_room_keys: AtomicBool::new(false),
        backwards_pagination: BackwardsPagination::default(),
        live_thread_root_event_id: target
            .focused_event_id
            .is_none()
            .then_some(target.thread_root_event_id)
            .flatten()
            .and_then(|root| OwnedEventId::try_from(root).ok()),
        carried,
        projection_flushes,
        reached_end: AtomicBool::new(target.focused_event_id.is_none()),
        is_paginating_forwards: AtomicBool::new(false),
        pinned_messages,
        subscription,
        pinned_messages_subscription,
        typing_follower: std::sync::Mutex::new(typing_follower),
    });
    // The SDK also downloads missing keys from backup on its own, but only
    // logs failures; doing it here lets the chat explain why messages stay
    // undecryptable.
    if has_unable_to_decrypt_messages {
        let room_timeline = room_timeline.clone();
        spawn(async move {
            let _ = download_missing_room_keys(&room_timeline).await;
        });
    }
    room_timeline
}

/// Yields whenever the event cache behind a live timeline drops its loaded
/// events, as a limited sync after reconnecting does. Focused timelines don't
/// follow the event cache.
async fn subscribe_to_event_cache_clears(
    room: &Room,
    target: TimelineTarget<'_>,
) -> BoxStream<'static, ()> {
    if target.focused_event_id.is_some() {
        return stream::pending().boxed();
    }
    let Ok((event_cache, _drop_handles)) = room.event_cache().await else {
        return stream::pending().boxed();
    };
    match target.thread_root_event_id {
        None => {
            let Ok((_, subscriber)) = event_cache.subscribe().await else {
                return stream::pending().boxed();
            };
            stream::unfold(subscriber, |mut subscriber| async move {
                loop {
                    match subscriber.recv().await {
                        Ok(RoomEventCacheUpdate::UpdateTimelineEvents(update))
                            if diffs_clear_events(&update.diffs) =>
                        {
                            return Some(((), subscriber));
                        }
                        Ok(_) => {}
                        Err(RecvError::Lagged(_)) => return Some(((), subscriber)),
                        Err(RecvError::Closed) => return None,
                    }
                }
            })
            .boxed()
        }
        Some(thread_root_event_id) => {
            let Ok(thread_root_event_id) = OwnedEventId::try_from(thread_root_event_id) else {
                return stream::pending().boxed();
            };
            let Ok((_, receiver)) = event_cache.subscribe_to_thread(thread_root_event_id).await
            else {
                return stream::pending().boxed();
            };
            stream::unfold(receiver, |mut receiver| async move {
                loop {
                    match receiver.recv().await {
                        Ok(update) if diffs_clear_events(&update.diffs) => {
                            return Some(((), receiver));
                        }
                        Ok(_) => {}
                        Err(RecvError::Lagged(_)) => return Some(((), receiver)),
                        Err(RecvError::Closed) => return None,
                    }
                }
            })
            .boxed()
        }
    }
}

fn diffs_clear_events<T>(diffs: &[VectorDiff<T>]) -> bool {
    diffs.iter().any(|diff| matches!(diff, VectorDiff::Clear))
}

/// matrix-sdk-ui 0.18 corrupts a timeline whose event cache is cleared while
/// local echoes are shown: `TimelineStateTransaction::clear` removes the
/// remote items one by one but keeps their entries in the event index mapping,
/// so later removals by event cache index hit the wrong item. An image sent
/// while offline then shows twice, because its sync echo fails to replace the
/// copy the send queue cached. A timeline built afresh from the cleared event
/// cache is consistent again.
///
/// The rebuilt timeline is built from what the event cache holds locally and
/// replaces the stale one right away, so commands never wait for the network.
/// It carries the history the stale one showed (see [`CarriedHistory`]) and
/// paginates back to it in turn with every other pagination of the timeline,
/// under the SDK's request policy like any of them. A failed page leaves the
/// carried history shown; the next pagination, e.g. Dart's, carries on.
///
/// Boxed because it builds the timeline whose subscription spawns it.
fn rebuild_live_timeline(
    room_id: String,
    thread_root_event_id: Option<String>,
    stale_timeline: Arc<Timeline>,
    shown: Vec<ChatMessageData>,
) -> BoxFuture<'static, ()> {
    async move {
        let target = TimelineTarget {
            room_id: &room_id,
            thread_root_event_id: thread_root_event_id.as_deref(),
            focused_event_id: None,
        };
        let key = target.key();
        let Ok(client) = current_client().await else {
            return;
        };
        let Some(stale) = settled_timeline(&key, &stale_timeline, &client).await else {
            return;
        };
        let shown = ShownHistory {
            messages: shown,
            reaches_start: stale.backwards_pagination.reached_start()
                || stale.carried.reaches_start,
        };
        let cancelled = Arc::new(CancellationToken::new());
        let creation = {
            let mut timelines = ROOM_TIMELINES.write().await;
            if !matches!(
                timelines.get(&key),
                Some(RoomTimelineEntry::Ready(current)) if Arc::ptr_eq(current, &stale)
            ) {
                return;
            }
            let creation = recreate_live_timeline(
                client.clone(),
                room_id.clone(),
                thread_root_event_id.clone(),
                shown,
                cancelled.clone(),
            )
            .boxed()
            .shared();
            timelines.insert(
                key.clone(),
                RoomTimelineEntry::Creating(TimelineCreation {
                    client: client.clone(),
                    timeline: creation.clone(),
                    cancelled: cancelled.clone(),
                }),
            );
            stale.abort_subscriptions();
            creation
        };
        let result = creation.await;
        match settle_creation(&key, &client, &cancelled, result).await {
            Ok(rebuilt) => fill_carried_history(&key, &rebuilt).await,
            // Dart learns that what it paginated no longer holds; its next
            // page opens the timeline afresh.
            Err(_) if !cancelled.is_cancelled() => {
                crate::ffi::events::timeline_reset(&key);
            }
            Err(_) => {}
        }
    }
    .boxed()
}

/// The ready timeline under `key` once it is `timeline`'s, waiting for a
/// creation in progress: a clear the timeline saw before it was published
/// still needs its rebuild.
async fn settled_timeline(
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

async fn is_current_timeline(key: &str, room_timeline: &Arc<RoomTimelineState>) -> bool {
    matches!(
        ROOM_TIMELINES.read().await.get(key),
        Some(RoomTimelineEntry::Ready(current)) if Arc::ptr_eq(current, room_timeline)
    )
}

/// Whether another timeline took over from `room_timeline` under `key`, or is
/// being built to, as opposed to it still being there or having been closed.
async fn is_replaced_timeline(key: &str, room_timeline: &Arc<RoomTimelineState>) -> bool {
    match ROOM_TIMELINES.read().await.get(key) {
        Some(RoomTimelineEntry::Ready(current)) => !Arc::ptr_eq(current, room_timeline),
        Some(RoomTimelineEntry::Creating(_)) => true,
        None => false,
    }
}

/// What the timeline being replaced showed.
struct ShownHistory {
    messages: Vec<ChatMessageData>,
    reaches_start: bool,
}

static REBUILT_TIMELINES: AtomicU64 = AtomicU64::new(0);

async fn recreate_live_timeline(
    client: Arc<Client>,
    room_id: String,
    thread_root_event_id: Option<String>,
    shown: ShownHistory,
    cancelled: Arc<CancellationToken>,
) -> HubResult<Arc<RoomTimelineState>> {
    let target = TimelineTarget {
        room_id: &room_id,
        thread_root_event_id: thread_root_event_id.as_deref(),
        focused_event_id: None,
    };
    let room = client
        .get_room(
            &matrix_sdk::ruma::RoomId::parse(&room_id)
                .map_err(|error| HubError::sdk("Invalid room id", &error))?,
        )
        .ok_or_else(|| HubError::not_found("Room not found"))?;
    // Followed from before the build, so a clear right after it rebuilds
    // again instead of slipping past both timelines.
    let clears = subscribe_to_event_cache_clears(&room, target).await;
    let rebuild = REBUILT_TIMELINES.fetch_add(1, Ordering::Relaxed) + 1;
    let built = build_timeline(&client, target, Some(format!("r{rebuild}-"))).await?;
    if cancelled.is_cancelled() {
        return Err(timeline_session_ended());
    }
    let tracking = Tracking {
        inherited_ids: InheritedMessageIds::of(&shown.messages),
        carried: CarriedHistory::of(shown.messages, shown.reaches_start),
        clears: Some(clears),
        cancelled: Some(cancelled.clone()),
        replaces: true,
    };
    let room_timeline = track_timeline(built, target, tracking).await;
    if cancelled.is_cancelled() {
        return Err(timeline_session_ended());
    }
    Ok(room_timeline)
}

const CARRIED_HISTORY_BATCH: u16 = 100;

/// Paginates `room_timeline` back until it holds the history it carries,
/// unless it is replaced first; its successor carries that history on.
/// Returns whether the start of the room (or thread) is loaded, and stops at
/// the first failure.
async fn backfill_carried_history(
    key: &str,
    room_timeline: &Arc<RoomTimelineState>,
) -> HubResult<bool> {
    while room_timeline.carried.is_carrying() && is_current_timeline(key, room_timeline).await {
        let reached_start = room_timeline
            .backwards_pagination
            .paginate(
                CARRIED_HISTORY_BATCH,
                std::future::pending(),
                |batch_size| paginate_backwards_once(room_timeline, batch_size),
            )
            .await
            .unwrap_or(Ok(false))?;
        if reached_start {
            // Whatever is still carried is gone from the room.
            room_timeline.carried.release();
            room_timeline.flush_projection().await;
        }
    }
    if room_timeline.carried.reaches_start && !room_timeline.carried.is_carrying() {
        room_timeline.backwards_pagination.mark_reached_start();
    }
    Ok(room_timeline.backwards_pagination.reached_start())
}

/// Loads the history `room_timeline` carries back. A failed page leaves the
/// carried history shown and a gap below it, which Dart is told about: it may
/// still believe it shows the start of the room and paginate no more. Loading
/// carries on once sync recovers, as that is when the network is back, or
/// with Dart's next page.
async fn fill_carried_history(key: &str, room_timeline: &Arc<RoomTimelineState>) {
    let mut recoveries = subscribe_to_sync_recoveries();
    loop {
        recoveries.mark_unchanged();
        let filled = backfill_carried_history(key, room_timeline).await;
        if !is_current_timeline(key, room_timeline).await {
            return;
        }
        match filled {
            Ok(reached_start) => {
                crate::ffi::events::timeline_history_gap(key, true, reached_start);
                return;
            }
            Err(_) => crate::ffi::events::timeline_history_gap(key, false, false),
        }
        tokio::select! {
            () = room_timeline.closed.cancelled() => return,
            recovered = recoveries.changed() => {
                if recovered.is_err() {
                    return;
                }
            }
        }
    }
}

/// Loads one batch of older events into the event cache behind a live
/// timeline and waits until the timeline has taken them in, which `Timeline::
/// paginate_backwards` returns before. Returns whether the start was
/// reached.
async fn load_older_events(room_timeline: &RoomTimelineState, batch_size: u16) -> HubResult<bool> {
    let timeline = &room_timeline.timeline;
    let to_error = |error: matrix_sdk::event_cache::EventCacheError| {
        HubError::sdk("Failed to load previous messages", &error)
    };
    let (room_event_cache, _drop_handles) =
        timeline.room().event_cache().await.map_err(to_error)?;
    let handled = room_timeline.handled_events.record_from_now();
    let outcome = match room_timeline.live_thread_root_event_id.as_deref() {
        None => room_event_cache
            .pagination()
            .run_backwards_once(batch_size)
            .await
            .map_err(to_error)?,
        Some(thread_root_event_id) => room_event_cache
            .thread_pagination(thread_root_event_id.to_owned())
            .await
            .map_err(to_error)?
            .run_backwards_once(batch_size)
            .await
            .map_err(to_error)?,
    };
    tokio::select! {
        () = handled.wait_for_any(&outcome.events) => {}
        // The timeline stops taking in updates with its subscriptions.
        () = room_timeline.closed.cancelled() => return Ok(outcome.reached_start),
    }
    // Waits for the timeline's state, held for writing while the update the
    // filter saw is applied.
    timeline.items().await;
    Ok(outcome.reached_start)
}

/// The items a diff batch adds or replaces.
fn timeline_diff_items(
    diffs: &[VectorDiff<Arc<TimelineItem>>],
) -> impl Iterator<Item = &TimelineItem> {
    diffs
        .iter()
        .flat_map(|diff| match diff {
            VectorDiff::Append { values } | VectorDiff::Reset { values } => {
                values.iter().collect::<Vec<_>>()
            }
            VectorDiff::PushFront { value }
            | VectorDiff::PushBack { value }
            | VectorDiff::Insert { value, .. }
            | VectorDiff::Set { value, .. } => vec![value],
            VectorDiff::Clear
            | VectorDiff::PopFront
            | VectorDiff::PopBack
            | VectorDiff::Remove { .. }
            | VectorDiff::Truncate { .. } => Vec::new(),
        })
        .map(AsRef::as_ref)
}

/// Applies timeline diffs to both the raw `items` and the visible `messages`
/// list in lock-step, returning the position-based edits to replay onto the
/// published snapshot.
///
/// Maintaining `messages` incrementally avoids rebuilding the entire
/// `Vec<ChatMessageData>` on every diff batch. The invariant
/// `messages.len() == visible_message_count(items)` holds because
/// `timeline_item_to_chat_message` yields `Some` exactly for items that
/// `timeline_item_is_visible_message` accepts.
fn apply_timeline_diffs(
    items: &mut Vec<Arc<TimelineItem>>,
    messages: &mut Vec<ChatMessageData>,
    diffs: Vec<VectorDiff<Arc<TimelineItem>>>,
    projection: &MessageProjection<'_>,
) -> Vec<MessageListDiff> {
    let mut message_diffs = Vec::new();
    let mut should_rebuild_for_poll_update = false;
    let to_message = |item: &Arc<TimelineItem>| projection.message(item, &HashMap::new());

    for diff in diffs {
        match diff {
            VectorDiff::Append { values } => {
                let index = messages.len();
                let appended = values
                    .iter()
                    .filter_map(|item| {
                        should_rebuild_for_poll_update |= timeline_item_is_poll_related(item);
                        to_message(item)
                    })
                    .collect::<Vec<_>>();
                items.extend(values);
                if !appended.is_empty() {
                    messages.extend(appended.iter().cloned());
                    message_diffs.push(MessageListDiff::Insert {
                        index,
                        messages: appended,
                    });
                }
            }
            VectorDiff::Clear => {
                if !items.is_empty() {
                    message_diffs.push(MessageListDiff::Clear);
                }
                items.clear();
                messages.clear();
            }
            VectorDiff::PushFront { value } => {
                should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                let message = to_message(&value);
                items.insert(0, value);
                if let Some(message) = message {
                    messages.insert(0, message.clone());
                    message_diffs.push(MessageListDiff::Insert {
                        index: 0,
                        messages: vec![message],
                    });
                }
            }
            VectorDiff::PushBack { value } => {
                let index = messages.len();
                should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                let message = to_message(&value);
                items.push(value);
                if let Some(message) = message {
                    messages.push(message.clone());
                    message_diffs.push(MessageListDiff::Insert {
                        index,
                        messages: vec![message],
                    });
                }
            }
            VectorDiff::PopFront => {
                if !items.is_empty() {
                    if timeline_item_is_visible_message(&items[0]) {
                        messages.remove(0);
                        message_diffs.push(MessageListDiff::Remove { index: 0 });
                    }
                    items.remove(0);
                }
            }
            VectorDiff::PopBack => {
                if let Some(last_item) = items.last()
                    && timeline_item_is_visible_message(last_item)
                {
                    let index = messages.len().saturating_sub(1);
                    messages.pop();
                    message_diffs.push(MessageListDiff::Remove { index });
                }
                items.pop();
            }
            VectorDiff::Insert { index, value } => {
                if index <= items.len() {
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                    let message = to_message(&value);
                    items.insert(index, value);
                    if let Some(message) = message {
                        messages.insert(message_index, message.clone());
                        message_diffs.push(MessageListDiff::Insert {
                            index: message_index,
                            messages: vec![message],
                        });
                    }
                }
            }
            VectorDiff::Set { index, value } => {
                if index < items.len() {
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&items[index]);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&value);
                    let previous_message = to_message(&items[index]);
                    let next_message = to_message(&value);
                    items[index] = value;
                    match (previous_message, next_message) {
                        (Some(previous), Some(next)) if previous != next => {
                            messages[message_index] = next.clone();
                            message_diffs.push(MessageListDiff::Set {
                                index: message_index,
                                message: Box::new(next),
                            });
                        }
                        (Some(_), None) => {
                            messages.remove(message_index);
                            message_diffs.push(MessageListDiff::Remove {
                                index: message_index,
                            });
                        }
                        (None, Some(next)) => {
                            messages.insert(message_index, next.clone());
                            message_diffs.push(MessageListDiff::Insert {
                                index: message_index,
                                messages: vec![next],
                            });
                        }
                        _ => {}
                    }
                }
            }
            VectorDiff::Remove { index } => {
                if index < items.len() {
                    let message_index = visible_message_count_before(items, index);
                    should_rebuild_for_poll_update |= timeline_item_is_poll_related(&items[index]);
                    if timeline_item_is_visible_message(&items[index]) {
                        messages.remove(message_index);
                        message_diffs.push(MessageListDiff::Remove {
                            index: message_index,
                        });
                    }
                    items.remove(index);
                }
            }
            VectorDiff::Truncate { length } => {
                if length < items.len() {
                    let new_message_length = visible_message_count_before(items, length);
                    if new_message_length < messages.len() {
                        messages.truncate(new_message_length);
                        message_diffs.push(MessageListDiff::Truncate {
                            length: new_message_length,
                        });
                    }
                    items.truncate(length);
                }
            }
            VectorDiff::Reset { values } => {
                *items = values.into_iter().collect();
                *messages = timeline_items_to_chat_messages(items, projection);
                message_diffs.push(MessageListDiff::Reset(messages.clone()));
            }
        }
    }

    if should_rebuild_for_poll_update {
        let rebuilt_messages = timeline_items_to_chat_messages(items, projection);
        if rebuilt_messages != *messages {
            *messages = rebuilt_messages.clone();
            return vec![MessageListDiff::Reset(rebuilt_messages)];
        }
    }

    message_diffs
}

fn timeline_items_to_chat_messages(
    items: &[Arc<TimelineItem>],
    projection: &MessageProjection<'_>,
) -> Vec<ChatMessageData> {
    let poll_results = poll_results_from_timeline_items(items);
    items
        .iter()
        .filter_map(|item| projection.message(item, &poll_results))
        .collect()
}

/// Room and timeline state every projected message depends on.
struct MessageProjection<'a> {
    permissions: RoomMessagePermissions,
    own_user_id: &'a UserId,
    pinned_event_ids: &'a HashSet<String>,
    send_queue_paused: bool,
    inherited_ids: &'a InheritedMessageIds,
}

impl MessageProjection<'_> {
    fn message(
        &self,
        item: &TimelineItem,
        poll_results: &HashMap<String, PollResultData>,
    ) -> Option<ChatMessageData> {
        timeline_item_to_chat_message(
            item,
            self.permissions,
            self.own_user_id,
            poll_results,
            self.pinned_event_ids,
            self.send_queue_paused,
        )
        .map(|message| self.inherited_ids.apply(message))
    }
}

fn visible_message_count(items: &[Arc<TimelineItem>]) -> usize {
    items
        .iter()
        .filter(|item| timeline_item_is_visible_message(item))
        .count()
}

fn visible_message_count_before(items: &[Arc<TimelineItem>], index: usize) -> usize {
    visible_message_count(&items[..index.min(items.len())])
}

fn timeline_items_to_unable_to_decrypt_session_ids(items: &[Arc<TimelineItem>]) -> Vec<String> {
    items
        .iter()
        .filter_map(|item| {
            let event = item.as_event()?;
            if !event.content().is_unable_to_decrypt() {
                return None;
            }
            event_original_json_session_id(event)
        })
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect()
}

fn event_original_json_session_id(
    event: &matrix_sdk_ui::timeline::EventTimelineItem,
) -> Option<String> {
    let raw_json = event.original_json()?.json().get();
    let raw_event: serde_json::Value = serde_json::from_str(raw_json).ok()?;
    raw_event
        .get("content")?
        .get("session_id")?
        .as_str()
        .map(str::to_owned)
}

pub(super) fn spawn_active_timeline_decryption_retry() {
    spawn(async {
        retry_active_timeline_decryption().await;
        push_room_list_update().await;
    });
}

pub(super) async fn retry_active_timeline_decryption() {
    if IS_RETRYING_TIMELINE_DECRYPTION.swap(true, Ordering::AcqRel) {
        return;
    }

    let timelines = {
        let timelines = ROOM_TIMELINES.read().await;
        timelines
            .values()
            .filter_map(|entry| match entry {
                RoomTimelineEntry::Ready(timeline) => Some(timeline.clone()),
                RoomTimelineEntry::Creating(_) => None,
            })
            .collect::<Vec<_>>()
    };

    for room_timeline in timelines {
        if room_timeline
            .unable_to_decrypt_session_ids
            .read()
            .await
            .is_empty()
        {
            continue;
        }
        download_missing_room_keys(&room_timeline).await;
    }

    IS_RETRYING_TIMELINE_DECRYPTION.store(false, Ordering::Release);
}

/// Downloads the keys of the room's undecryptable messages from key backup,
/// then retries decrypting them. The outcome is reported through the
/// `room_key_download` event, not the result.
pub async fn retry_room_decryption(room_id: &str) -> HubResult<()> {
    let room_timeline = ensure_room_timeline(room_id)
        .await
        .ok_or_else(|| HubError::not_found("Room timeline is not available"))?;
    download_missing_room_keys(&room_timeline).await;
    Ok(())
}

/// Reports via `room_key_download` whether every key could be obtained, and
/// if not, whether retrying can help.
async fn download_missing_room_keys(room_timeline: &RoomTimelineState) {
    if room_timeline
        .is_downloading_room_keys
        .swap(true, Ordering::AcqRel)
    {
        return;
    }

    let session_ids = room_timeline
        .unable_to_decrypt_session_ids
        .read()
        .await
        .clone();
    let room = room_timeline.timeline.room();
    let room_id = room.room_id();
    let backups = room.client().encryption().backups();
    let mut outcome = KeyDownloadOutcome::default();
    for session_id in &session_ids {
        match backups.download_room_key(room_id, session_id).await {
            Ok(true) => {}
            Ok(false) => {
                outcome.status = RoomKeyDownloadStatus::BackupUnavailable;
                break;
            }
            Err(error) => outcome.record_error(&error),
        }
    }
    if !session_ids.is_empty() {
        room_timeline.timeline.retry_decryption(session_ids).await;
    }

    room_timeline
        .is_downloading_room_keys
        .store(false, Ordering::Release);
    crate::ffi::events::room_key_download(&RoomKeyDownloadData {
        room_id: room_id.to_string(),
        status: outcome.status,
        error_code: outcome.error.as_ref().map(|error| error.code),
        details: outcome.error.map(|error| error.message),
    });
}

#[derive(Default)]
struct KeyDownloadOutcome {
    status: RoomKeyDownloadStatus,
    error: Option<HubError>,
}

impl KeyDownloadOutcome {
    /// A retryable failure outranks keys missing from the backup, so the user
    /// is still offered a retry when some keys might yet be downloaded.
    fn record_error(&mut self, error: &matrix_sdk::Error) {
        let status = if matches!(error.client_api_error_kind(), Some(ErrorKind::NotFound)) {
            RoomKeyDownloadStatus::KeysNotInBackup
        } else {
            RoomKeyDownloadStatus::Failed
        };
        if self.status == RoomKeyDownloadStatus::Complete
            || (self.status == RoomKeyDownloadStatus::KeysNotInBackup
                && status == RoomKeyDownloadStatus::Failed)
        {
            self.status = status;
            self.error = Some(HubError::sdk(
                "Could not download keys from key backup",
                error,
            ));
        }
    }
}

pub async fn load_previous_room_messages(
    target: TimelineTarget<'_>,
    limit: u32,
) -> HubResult<bool> {
    let key = target.key();
    let event_limit = limit.clamp(1, 100) as u16;
    loop {
        let Some(room_timeline) = ensure_timeline(target).await else {
            return Err("Room timeline is not available".into());
        };
        let reached_start = if room_timeline.carried.is_carrying() {
            backfill_carried_history(&key, &room_timeline).await
        } else {
            let timeline = room_timeline.timeline.clone();
            room_timeline
                .backwards_pagination
                .paginate(
                    event_limit,
                    std::future::pending(),
                    |event_limit| async move { timeline.paginate_backwards(event_limit).await },
                )
                .await
                .unwrap_or(Ok(false))
                .map_err(|error| format!("Failed to load previous messages: {error}").into())
        };
        // What Dart learns must hold for the timeline it shows, not for one a
        // rebuild replaced meanwhile. A closed timeline stays closed.
        if !is_replaced_timeline(&key, &room_timeline).await {
            return reached_start;
        }
    }
}

/// One backwards pagination of a live timeline that sends at most one
/// request and returns only once `messages` shows its result, so callers can
/// scan the projection and budget or cancel between requests.
///
/// `Timeline::paginate_backwards` cannot be used here: once the history it
/// holds back is shown, it keeps requesting while the server returns empty
/// pages, and it returns before the loaded events reach the projection.
pub(super) async fn paginate_backwards_once(
    room_timeline: &RoomTimelineState,
    batch_size: u16,
) -> HubResult<bool> {
    let timeline = &room_timeline.timeline;
    let first_shown = room_timeline.flush_projection().await;
    let items = timeline.items().await;
    let held_back = match &first_shown {
        Some(first_shown) => items
            .iter()
            .position(|item| item.unique_id() == first_shown)
            .unwrap_or(0),
        None => items.len(),
    };
    if held_back > 0 {
        // Revealing at most the held back items never reaches the network.
        let reveal = held_back.min(batch_size.into()) as u16;
        timeline
            .paginate_backwards(reveal)
            .await
            .map_err(|error| HubError::sdk("Failed to load previous messages", &error))?;
        room_timeline.flush_projection().await;
        return Ok(false);
    }

    let reached_start = load_older_events(room_timeline, batch_size).await?;
    room_timeline.flush_projection().await;
    Ok(reached_start)
}

/// Fetches the message the reply `event_id` quotes with a single request,
/// unless the SDK already has it or is fetching it; the reply's details in the
/// timeline then show it. Returns `false` if the timeline does not hold the
/// reply, e.g. one carried over from the timeline a rebuilt one replaced: it
/// can be asked for again once the timeline holds it.
pub async fn fetch_reply_details(target: TimelineTarget<'_>, event_id: &str) -> HubResult<bool> {
    let event_id = OwnedEventId::try_from(event_id)
        .map_err(|error| HubError::sdk("Invalid event id", &error))?;
    let room_timeline = try_ensure_timeline(target).await?;
    match room_timeline
        .timeline
        .fetch_details_for_event(&event_id)
        .await
    {
        Ok(()) => Ok(true),
        Err(matrix_sdk_ui::timeline::Error::EventNotInTimeline(_)) => Ok(false),
        Err(error) => Err(HubError::sdk(
            "Could not load the replied-to message",
            &error,
        )),
    }
}

/// Returns whether the newest event of the room (or thread) has been reached,
/// which is always the case for live timelines.
pub async fn load_next_room_messages(target: TimelineTarget<'_>, limit: u32) -> HubResult<bool> {
    let room_timeline = try_ensure_timeline(target).await?;

    if room_timeline.reached_end.load(Ordering::Acquire) {
        return Ok(true);
    }

    if room_timeline
        .is_paginating_forwards
        .swap(true, Ordering::AcqRel)
    {
        return Ok(room_timeline.reached_end.load(Ordering::Acquire));
    }

    let event_limit = limit.clamp(1, 100) as u16;
    let result = room_timeline.timeline.paginate_forwards(event_limit).await;
    room_timeline
        .is_paginating_forwards
        .store(false, Ordering::Release);

    let reached_end =
        result.map_err(|error| HubError::sdk("Failed to load newer messages", &error))?;
    if reached_end {
        room_timeline.reached_end.store(true, Ordering::Release);
    }
    Ok(reached_end)
}

#[cfg(test)]
mod tests {
    use super::*;

    const ROOM: &str = "!room:localhost";
    const ROOT: &str = "$root";
    const OTHER_ROOM: &str = "!other:localhost";
    const SESSION: u64 = 0;
    const EVENT: &str = "$event";

    fn focused(thread_root_event_id: Option<&'static str>) -> TimelineTarget<'static> {
        TimelineTarget {
            room_id: ROOM,
            thread_root_event_id,
            focused_event_id: Some(EVENT),
        }
    }

    fn room_ids(count: usize) -> Vec<String> {
        (0..count)
            .map(|index| format!("!room{index}:localhost"))
            .collect()
    }

    /// A timeline left behind by the previous account, e.g. one whose
    /// creation finished after the switch cleared the cache.
    #[tokio::test]
    async fn a_cached_timeline_of_another_session_is_never_handed_out() {
        use super::super::{
            session::{MAIN_SESSION_TESTS, replace_client_for_tests},
            test_homeserver::{RECORDED_ROOM_ID, recorded_client},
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
        let Some(handed_out) = handed_out else {
            panic!("no timeline was handed out");
        };
        assert!(is_bound_to(&handed_out, &next));
        assert!(!is_bound_to(&handed_out, &previous));
    }

    #[test]
    fn retention_keeps_shown_and_recently_opened_main_timelines() {
        let rooms = room_ids(MAX_RETAINED_MAIN_TIMELINES + 2);
        let mut retention = MainTimelineRetention::default();
        for room in &rooms {
            retention.open(room, SESSION, SESSION);
            retention.close(room, SESSION, SESSION);
        }
        let shown = &rooms[0];
        retention.open(shown, SESSION, SESSION);
        for room in &rooms[2..] {
            retention.open(room, SESSION, SESSION);
            retention.close(room, SESSION, SESSION);
        }

        let thread_key = TimelineTarget::thread(&rooms[1], ROOT).key();
        let keys = rooms
            .iter()
            .cloned()
            .chain([thread_key])
            .collect::<Vec<_>>();
        assert_eq!(retention.evictable(keys.iter()), vec![rooms[1].clone()]);

        retention.close(shown, SESSION, SESSION);
        let never_opened = "!other:localhost".to_owned();
        let keys = [shown.clone(), never_opened.clone()];
        assert_eq!(retention.evictable(keys.iter()), keys.to_vec());
        assert!(retention.open_views.is_empty());
    }

    #[test]
    fn retention_counts_every_view_of_a_room() {
        let mut retention = MainTimelineRetention::default();
        let room = ROOM.to_owned();
        retention.open(ROOM, SESSION, SESSION);
        retention.open(ROOM, SESSION, SESSION);
        retention.close(ROOM, SESSION, SESSION);
        retention.forget(ROOM);
        assert!(retention.evictable([room.clone()].iter()).is_empty());

        retention.close(ROOM, SESSION, SESSION);
        assert_eq!(retention.evictable([room.clone()].iter()), vec![room]);
    }

    #[test]
    fn retention_pairs_a_close_that_overtakes_its_open() {
        let mut retention = MainTimelineRetention::default();
        let room = ROOM.to_owned();
        retention.close(ROOM, SESSION, SESSION);
        retention.open(ROOM, SESSION, SESSION);
        assert!(retention.open_views.is_empty());

        retention.close(ROOM, SESSION, SESSION);
        retention.open(ROOM, SESSION, SESSION);
        retention.open(ROOM, SESSION, SESSION);
        assert!(retention.evictable([room.clone()].iter()).is_empty());
        retention.close(ROOM, SESSION, SESSION);
        assert!(retention.open_views.is_empty());
    }

    #[test]
    fn retention_ignores_views_of_a_replaced_session() {
        const NEXT: u64 = SESSION + 1;
        let mut retention = MainTimelineRetention::default();
        let room = ROOM.to_owned();
        retention.open(ROOM, SESSION, SESSION);
        retention.clear(NEXT);
        retention.close(ROOM, SESSION, NEXT);
        retention.open(ROOM, NEXT, NEXT);
        retention.close(ROOM, NEXT, NEXT);
        assert!(retention.open_views.is_empty());
        retention.forget(ROOM);
        assert_eq!(retention.evictable([room.clone()].iter()), vec![room]);
    }

    #[test]
    fn retention_drops_balances_counted_before_the_next_session_is_installed() {
        const NEXT: u64 = SESSION + 1;
        let mut retention = MainTimelineRetention::default();
        retention.clear(SESSION);
        retention.open(ROOM, SESSION, SESSION);
        retention.open(OTHER_ROOM, NEXT, NEXT);
        assert!(!retention.is_shown(ROOM));
        assert!(!retention.recent.contains(&ROOM.to_owned()));
        assert!(retention.is_shown(OTHER_ROOM));
    }

    #[test]
    fn retention_ignores_a_stale_open() {
        const NEXT: u64 = SESSION + 1;
        let mut retention = MainTimelineRetention::default();
        retention.clear(NEXT);
        retention.open(ROOM, SESSION, NEXT);
        assert!(retention.open_views.is_empty());
        assert!(retention.recent.is_empty());

        retention.open(ROOM, NEXT, NEXT);
        retention.close(ROOM, SESSION, NEXT);
        assert!(retention.is_shown(ROOM));
    }

    #[test]
    fn retention_pairs_a_close_that_overtakes_its_open_after_a_session_switch() {
        const NEXT: u64 = SESSION + 1;
        let mut retention = MainTimelineRetention::default();
        retention.open(ROOM, SESSION, SESSION);
        retention.clear(NEXT);
        retention.close(ROOM, NEXT, NEXT);
        retention.open(ROOM, NEXT, NEXT);
        assert!(retention.open_views.is_empty());
    }

    #[test]
    fn keys_tell_live_thread_and_focused_timelines_apart() {
        assert_eq!(TimelineTarget::room(ROOM).key(), ROOM);
        assert_eq!(
            TimelineTarget::thread(ROOM, ROOT).key(),
            "!room:localhost|thread|$root"
        );
        assert_eq!(focused(None).key(), "!room:localhost|focus|$event");
        assert_eq!(
            focused(Some(ROOT)).key(),
            "!room:localhost|thread|$root|focus|$event"
        );
    }

    #[test]
    fn room_timeline_keys_cover_every_timeline_of_the_room_only() {
        for target in [
            TimelineTarget::room(ROOM),
            TimelineTarget::thread(ROOM, ROOT),
            focused(None),
            focused(Some(ROOT)),
        ] {
            assert!(is_room_timeline_key(ROOM, &target.key()));
        }
        assert!(!is_room_timeline_key(ROOM, "!room:localhost.other"));
        assert!(!is_room_timeline_key(ROOM, "!other:localhost|focus|$event"));
    }

    #[test]
    fn only_the_live_main_timeline_is_kept_open() {
        assert!(TimelineTarget::room(ROOM).is_live_main());
        assert!(!TimelineTarget::thread(ROOM, ROOT).is_live_main());
        assert!(!focused(None).is_live_main());
        assert!(!focused(Some(ROOT)).is_live_main());
    }

    #[test]
    fn focused_room_timeline_hands_threaded_events_over() {
        let Ok(TimelineFocus::Event {
            target,
            num_context_events,
            thread_mode,
        }) = focused(None).focus()
        else {
            panic!("expected an event focus");
        };
        assert_eq!(target, EVENT);
        assert_eq!(num_context_events, FOCUSED_TIMELINE_CONTEXT_EVENTS);
        assert_eq!(
            thread_mode,
            TimelineEventFocusThreadMode::Automatic {
                hide_threaded_events: true
            }
        );
    }

    #[test]
    fn focused_thread_timeline_stays_on_the_thread() {
        let Ok(TimelineFocus::Event { thread_mode, .. }) = focused(Some(ROOT)).focus() else {
            panic!("expected an event focus");
        };
        assert_eq!(thread_mode, TimelineEventFocusThreadMode::ForceThread);
    }

    #[test]
    fn live_targets_keep_their_focus() {
        assert!(matches!(
            TimelineTarget::room(ROOM).focus(),
            Ok(TimelineFocus::Live {
                hide_threaded_events: true
            })
        ));
        assert!(matches!(
            TimelineTarget::thread(ROOM, ROOT).focus(),
            Ok(TimelineFocus::Thread { root_event_id }) if root_event_id == ROOT
        ));
    }

    #[test]
    fn invalid_focused_event_id_is_rejected() {
        let target = TimelineTarget {
            focused_event_id: Some("not an event id"),
            ..TimelineTarget::room(ROOM)
        };
        assert_eq!(
            target.focus().err().map(|error| error.code),
            Some(crate::error::ErrorCode::Invalid)
        );
    }

    #[test]
    fn focused_timeline_data_is_camel_case() {
        let data = FocusedTimelineData {
            thread_root_event_id: Some(ROOT.to_owned()),
        };
        assert_eq!(
            serde_json::to_string(&data).ok().as_deref(),
            Some(r#"{"threadRootEventId":"$root"}"#)
        );
    }
}
