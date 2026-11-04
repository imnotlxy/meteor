//! Where the user stopped reading a room: its `m.fully_read` marker and read
//! receipt, which follow what the user has seen and never move back.
//!
//! Each room's progress is kept here, so that what failed to reach the
//! server is sent again once sync recovers, and so that a marker is only
//! moved to an event known to come after the one it names. Events are
//! ordered by the event cache, which holds the live timeline's events and
//! those of the focused timelines open in the room's view.

use crate::client::session::registry::Session;
use crate::client::session::registry::SessionLocal;
use crate::client::{
    account::read_receipt_privacy::read_receipt_type,
    rooms::list::settle_room_read,
    timeline::read_receipt_retries::{forget_failed_read_progress, remember_failed_read_progress},
    timeline::{RoomTimelineState, TimelineTarget, ensure_timeline, open_focused_event_ids},
};
use crate::error::{HubError, HubResult};
use futures_util::{
    StreamExt,
    stream::{self, BoxStream},
};
use matrix_sdk::{
    Room, RoomState,
    event_cache::{EventFocusThreadMode, RoomEventCacheUpdate},
    room::MessagesOptions,
    ruma::{
        EventId, OwnedEventId, UInt,
        api::client::receipt::create_receipt::v3::ReceiptType,
        events::{
            fully_read::FullyReadEventContent,
            receipt::{ReceiptThread, ReceiptType as ReceiptEventType},
        },
    },
    serde_helpers::extract_thread_root,
};
use matrix_sdk_ui::timeline::TimelineItem;
use std::{
    cmp::Ordering,
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex as StdMutex, MutexGuard},
};
use tokio::sync::{Mutex, broadcast::error::RecvError};

/// Events loaded after an in-thread event to find the first one the room's
/// main view shows.
const MAIN_VIEW_CONTEXT_EVENTS: u32 = 20;

static READ_PROGRESS: SessionLocal<StdMutex<HashMap<String, Arc<Mutex<ReadProgress>>>>> =
    SessionLocal::new(|| StdMutex::new(HashMap::new()));

/// Per room, an unloaded in-thread `m.fully_read` event and the first event
/// after it outside any thread, which the main view's focused timeline is
/// loaded around instead, see [`unloaded_oldest_unread_event`].
static THREAD_ANCHOR_SUCCESSORS: SessionLocal<
    StdMutex<HashMap<String, (OwnedEventId, OwnedEventId)>>,
> = SessionLocal::new(|| StdMutex::new(HashMap::new()));

fn lock<T>(mutex: &StdMutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn progress_of(room_id: &str) -> Arc<Mutex<ReadProgress>> {
    let read_progress = READ_PROGRESS.current();
    lock(&read_progress)
        .entry(room_id.to_owned())
        .or_default()
        .clone()
}

/// The user left the room, so nothing more is to be sent there.
pub(in crate::client) fn forget_read_progress(room_id: &str) {
    let read_progress = READ_PROGRESS.current();
    lock(&read_progress).remove(room_id);
    let thread_anchor_successors = THREAD_ANCHOR_SUCCESSORS.current();
    lock(&thread_anchor_successors).remove(room_id);
}

/// The session ended; its progress must not be sent as the next one.
pub(in crate::client) fn clear_read_progress(ended: &Session) {
    lock(&READ_PROGRESS.of(ended)).clear();
    lock(&THREAD_ANCHOR_SUCCESSORS.of(ended)).clear();
}

fn thread_anchor_successor(room_id: &str) -> Option<(OwnedEventId, OwnedEventId)> {
    let thread_anchor_successors = THREAD_ANCHOR_SUCCESSORS.current();
    lock(&thread_anchor_successors).get(room_id).cloned()
}

pub(in crate::client) fn has_unread_messages(room: &Room) -> bool {
    room.num_unread_messages() > 0
}

/// The event to load a focused timeline of the room's main view around to
/// show where its unread messages start, when unread messages follow the
/// `m.fully_read` event but the live timeline has not loaded that event.
/// A room its own receipts count as read has nothing to show: its marker
/// may just have been left behind by a client that only sends those.
pub async fn unloaded_oldest_unread_event(room_id: &str) -> HubResult<Option<String>> {
    let room_timeline = ensure_timeline(TimelineTarget::room(room_id)).await?;
    // Boxed for the same reason as the read marker's boundary while tracking.
    let focus = Box::pin(unloaded_unread_focus(room_timeline.timeline.room())).await?;
    Ok(focus.map(|event_id| event_id.to_string()))
}

pub(in crate::client) async fn unloaded_unread_focus(
    room: &Room,
) -> HubResult<Option<OwnedEventId>> {
    if !has_unread_messages(room) {
        return Ok(None);
    }
    let Some(fully_read) = fully_read_event_id(room).await else {
        return Ok(None);
    };
    // Loaded, if maybe without a message of its own, such as an edit: the
    // live timeline places the marker after it.
    if ordered_event_ids(room, None).await.contains(&fully_read) {
        return Ok(None);
    }
    focus_for_fully_read(room, fully_read).await
}

/// `fully_read` itself, unless it is an in-thread reply, which only its
/// thread's view shows; then the first event after it outside any thread.
async fn focus_for_fully_read(
    room: &Room,
    fully_read: OwnedEventId,
) -> HubResult<Option<OwnedEventId>> {
    Ok(match main_view_focus(room, &fully_read).await? {
        MainViewFocus::Itself => Some(fully_read),
        MainViewFocus::After(successor) => {
            let thread_anchor_successors = THREAD_ANCHOR_SUCCESSORS.current();
            lock(&thread_anchor_successors)
                .insert(room.room_id().to_string(), (fully_read, successor.clone()));
            Some(successor)
        }
        MainViewFocus::Nothing => None,
    })
}

/// Where the room's main view shows `event_id`.
#[derive(Debug, PartialEq, Eq)]
pub(in crate::client) enum MainViewFocus {
    /// The event is not in a thread, so the main view can be focused on it.
    Itself,
    /// The event is an in-thread reply; this is the first event after it
    /// outside any thread.
    After(OwnedEventId),
    /// The event is an in-thread reply that nothing outside threads follows.
    Nothing,
}

/// Where a focused timeline of the room's main view is to be loaded to show
/// `event_id`: around it, unless it is an in-thread reply, which only its
/// thread's view shows.
pub(in crate::client) async fn main_view_focus(
    room: &Room,
    event_id: &EventId,
) -> HubResult<MainViewFocus> {
    if let Ok((event_cache, _drop_handles)) = room.event_cache().await
        && let Ok(Some(event)) = event_cache.find_event(event_id).await
        && extract_thread_root(event.raw()).is_none()
    {
        return Ok(MainViewFocus::Itself);
    }
    let context = room
        .event_with_context(event_id, false, UInt::from(MAIN_VIEW_CONTEXT_EVENTS), None)
        .await
        .map_err(|error| HubError::sdk("Failed to load the event's surroundings", &error))?;
    let Some(event) = context.event else {
        return Ok(MainViewFocus::Nothing);
    };
    if extract_thread_root(event.raw()).is_none() {
        return Ok(MainViewFocus::Itself);
    }
    let mut events = context.events_after;
    let mut next_batch = context.next_batch_token;
    loop {
        let outside_threads = events
            .iter()
            .filter(|event| extract_thread_root(event.raw()).is_none())
            .find_map(|event| event.event_id());
        if let Some(successor) = outside_threads {
            return Ok(MainViewFocus::After(successor));
        }
        let Some(from) = next_batch.take() else {
            return Ok(MainViewFocus::Nothing);
        };
        let page = room
            .messages(MessagesOptions::forward().from(from.as_str()))
            .await
            .map_err(|error| HubError::sdk("Failed to load the event's surroundings", &error))?;
        if page.chunk.is_empty() {
            return Ok(MainViewFocus::Nothing);
        }
        events = page.chunk;
        next_batch = page.end;
    }
}

pub(in crate::client) async fn fully_read_event_id(room: &Room) -> Option<OwnedEventId> {
    let raw = room
        .account_data_static::<FullyReadEventContent>()
        .await
        .ok()??;
    Some(raw.deserialize().ok()?.content.event_id)
}

/// The events `m.fully_read` of `room` moves to as sync brings it. `None`
/// when moves were missed, so the stored one is to be read again.
pub(in crate::client) async fn subscribe_to_fully_read_moves(
    room: &Room,
) -> BoxStream<'static, Option<OwnedEventId>> {
    let Ok((event_cache, _drop_handles)) = room.event_cache().await else {
        return stream::pending().boxed();
    };
    let Ok((_, subscriber)) = event_cache.subscribe().await else {
        return stream::pending().boxed();
    };
    stream::unfold(subscriber, |mut subscriber| async move {
        loop {
            match subscriber.recv().await {
                Ok(RoomEventCacheUpdate::MoveReadMarkerTo { event_id }) => {
                    return Some((Some(event_id), subscriber));
                }
                Ok(_) => {}
                Err(RecvError::Lagged(_)) => return Some((None, subscriber)),
                Err(RecvError::Closed) => return None,
            }
        }
    })
    .boxed()
}

/// Every event of a timeline in order, also those without an item of their
/// own: the live timeline's when `focused_event_id` is `None`, otherwise
/// those of the main view's timeline focused on it.
async fn ordered_event_ids(room: &Room, focused_event_id: Option<&EventId>) -> Vec<OwnedEventId> {
    let Ok((event_cache, _drop_handles)) = room.event_cache().await else {
        return Vec::new();
    };
    let events = match focused_event_id {
        None => event_cache.events().await.unwrap_or_default(),
        Some(focused_event_id) => match event_cache
            .get_event_focused_cache(focused_event_id.to_owned(), EventFocusThreadMode::Automatic)
            .await
        {
            Ok(Some(focused)) => focused.subscribe().await.0,
            _ => Vec::new(),
        },
    };
    events.iter().filter_map(|event| event.event_id()).collect()
}

/// Where a timeline's unread messages start among its items.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::client) enum ReadBoundary {
    /// Right after the item of the `m.fully_read` event.
    After(OwnedEventId),
    /// At the item of this event, the first with an item after a
    /// `m.fully_read` event that has none, such as an edit, a reaction or an
    /// in-thread reply.
    From(OwnedEventId),
}

/// Follows a timeline's `m.fully_read` event to where its unread messages
/// start.
pub(in crate::client) struct ReadMarkerAnchor {
    fully_read: Option<OwnedEventId>,
    /// The boundary last found for a `m.fully_read` event without an item,
    /// with the number of items then: found from all the timeline's events,
    /// which takes reading them all.
    resolved: Option<(ReadBoundary, usize)>,
}

impl ReadMarkerAnchor {
    pub(in crate::client) fn new(fully_read: Option<OwnedEventId>) -> Self {
        Self {
            fully_read,
            resolved: None,
        }
    }

    pub(in crate::client) fn move_to(&mut self, fully_read: Option<OwnedEventId>) {
        if self.fully_read != fully_read {
            self.fully_read = fully_read;
            self.resolved = None;
        }
    }

    pub(in crate::client) async fn boundary(
        &mut self,
        room: &Room,
        focused_event_id: Option<&EventId>,
        items: &[Arc<TimelineItem>],
    ) -> Option<ReadBoundary> {
        let fully_read = self.fully_read.clone()?;
        let item_event_ids = items
            .iter()
            .filter_map(|item| item.as_event()?.event_id())
            .collect::<HashSet<_>>();
        if item_event_ids.contains(&*fully_read) {
            return Some(ReadBoundary::After(fully_read));
        }
        if let Some((boundary, item_count)) = &self.resolved
            && *item_count == items.len()
        {
            return Some(boundary.clone());
        }
        let ordered = ordered_event_ids(room, focused_event_id).await;
        let first_with_item = match ordered.iter().position(|event_id| *event_id == fully_read) {
            Some(position) => ordered[position + 1..]
                .iter()
                .find(|event_id| item_event_ids.contains(&***event_id))
                .cloned(),
            // An in-thread `m.fully_read` event, which a focused timeline of
            // the main view was loaded after.
            None => thread_anchor_successor(room.room_id().as_str())
                .filter(|(anchor, successor)| {
                    *anchor == fully_read && item_event_ids.contains(&**successor)
                })
                .map(|(_, successor)| successor),
        };
        let boundary = first_with_item.map(ReadBoundary::From);
        self.resolved = boundary.clone().map(|boundary| (boundary, items.len()));
        boundary
    }
}

/// The order of the events of the room's open timelines.
struct EventOrder {
    /// Each timeline's events by their position in it.
    runs: Vec<HashMap<OwnedEventId, usize>>,
    thread_anchor_successor: Option<(OwnedEventId, OwnedEventId)>,
}

impl EventOrder {
    async fn of(room: &Room) -> Self {
        let positions = |event_ids: Vec<OwnedEventId>| {
            event_ids
                .into_iter()
                .enumerate()
                .map(|(position, event_id)| (event_id, position))
                .collect::<HashMap<_, _>>()
        };
        let mut runs = vec![positions(ordered_event_ids(room, None).await)];
        for focused_event_id in open_focused_event_ids(room.room_id().as_str()).await {
            runs.push(positions(
                ordered_event_ids(room, Some(&focused_event_id)).await,
            ));
        }
        Self {
            runs,
            thread_anchor_successor: thread_anchor_successor(room.room_id().as_str()),
        }
    }

    /// `None` when no timeline holds both.
    fn compare(&self, a: &EventId, b: &EventId) -> Option<Ordering> {
        if let Some(ordering) = self.compare_in_runs(a, b) {
            return Some(ordering);
        }
        // An in-thread event comes before the first event after it outside
        // threads, even though no timeline of the main view holds it.
        let (anchor, successor) = self.thread_anchor_successor.as_ref()?;
        let at_or_after_successor = |event_id: &EventId| {
            self.compare_in_runs(event_id, successor)?
                .is_ge()
                .then_some(())
        };
        if b == anchor {
            at_or_after_successor(a).map(|()| Ordering::Greater)
        } else if a == anchor {
            at_or_after_successor(b).map(|()| Ordering::Less)
        } else {
            None
        }
    }

    fn compare_in_runs(&self, a: &EventId, b: &EventId) -> Option<Ordering> {
        if a == b {
            return Some(Ordering::Equal);
        }
        self.runs
            .iter()
            .find_map(|run| Some(run.get(a)?.cmp(run.get(b)?)))
    }
}

/// How far the user has read the room, per marker: what to send next, and
/// whether it has been sent.
#[derive(Default)]
struct ReadProgress {
    fully_read: MarkerProgress,
    read: MarkerProgress,
    /// Seen as the room's newest message, so the whole room counts as read
    /// once its receipt is sent, unless a newer one arrived by then.
    settles_room_at: Option<OwnedEventId>,
}

impl ReadProgress {
    fn is_pending(&self) -> bool {
        self.fully_read.pending().is_some()
            || self.read.pending().is_some()
            || self.settles_room_at.is_some()
    }
}

#[derive(Default)]
struct MarkerProgress {
    target: Option<OwnedEventId>,
    sent: bool,
}

impl MarkerProgress {
    fn aim_at(&mut self, event_id: &EventId) {
        if self.target.as_deref() != Some(event_id) {
            self.target = Some(event_id.to_owned());
            self.sent = false;
        }
    }

    fn pending(&self) -> Option<&OwnedEventId> {
        self.target.as_ref().filter(|_| !self.sent)
    }
}

/// How a marker relates to the event the user has seen.
#[derive(PartialEq, Eq)]
enum Placement {
    /// It names an event before it, or none.
    Behind,
    /// It names that event or one after it.
    AtOrAhead,
    /// It names an event no open timeline holds alongside the seen one.
    Unknown,
}

fn placement(order: &EventOrder, seen: &EventId, markers: &[Option<&EventId>]) -> Placement {
    let mut placement = Placement::Behind;
    for marker in markers.iter().flatten() {
        match order.compare(seen, marker) {
            Some(Ordering::Greater) => {}
            Some(_) => return Placement::AtOrAhead,
            None => placement = Placement::Unknown,
        }
    }
    placement
}

/// Whether `event_id` is the newest message of the live timeline, local
/// echoes aside, which are the user's own messages being sent.
async fn is_newest_message(room_timeline: &RoomTimelineState, event_id: &EventId) -> bool {
    let messages = room_timeline.messages.read().await;
    let Some(position) = messages
        .iter()
        .rposition(|message| message.event_id.as_deref() == Some(event_id.as_str()))
    else {
        return false;
    };
    messages[position + 1..]
        .iter()
        .all(|message| message.event_id.is_none())
}

/// The events the user's public and private read receipts name: either can
/// be the newer one, as the user may have flipped "Send read receipts".
async fn own_read_receipts(room: &Room) -> [Option<OwnedEventId>; 2] {
    let own_receipt = async |receipt_type| {
        room.load_user_receipt(receipt_type, ReceiptThread::Main, room.own_user_id())
            .await
            .ok()
            .flatten()
            .map(|(event_id, _)| event_id)
    };
    [
        own_receipt(ReceiptEventType::Read).await,
        own_receipt(ReceiptEventType::ReadPrivate).await,
    ]
}

/// Aims the markers at `seen` where it is past what they name now.
async fn advance(
    room_timeline: &RoomTimelineState,
    progress: &mut ReadProgress,
    seen: &EventId,
    reached_latest: bool,
) {
    let room = room_timeline.timeline.room();
    let order = Box::pin(EventOrder::of(room)).await;
    // The newest message is past anything the markers could name, wherever
    // the user read before.
    let is_newest = reached_latest && is_newest_message(room_timeline, seen).await;
    let server_fully_read = fully_read_event_id(room).await;
    let fully_read = placement(
        &order,
        seen,
        &[
            server_fully_read.as_deref(),
            progress.fully_read.target.as_deref(),
        ],
    );
    // A marker no open timeline can place may name a newer event, seen in a
    // timeline that is closed by now: it stays.
    let moves_fully_read =
        fully_read == Placement::Behind || (fully_read == Placement::Unknown && is_newest);
    if moves_fully_read {
        progress.fully_read.aim_at(seen);
    }
    let [server_read, server_read_private] = own_read_receipts(room).await;
    let read = placement(
        &order,
        seen,
        &[
            server_read.as_deref(),
            server_read_private.as_deref(),
            progress.read.target.as_deref(),
        ],
    );
    // The receipt follows the read marker where it cannot be placed: one
    // left on an old event that is no longer loaded would never move on.
    let moves_read = read == Placement::Behind
        || (read == Placement::Unknown && (is_newest || moves_fully_read));
    if moves_read {
        progress.read.aim_at(seen);
    }
    if is_newest && (moves_read || read == Placement::AtOrAhead) {
        progress.settles_room_at = Some(seen.to_owned());
    }
}

/// Sends what `progress` has not sent yet, one request after the other: the
/// SDK refuses concurrent receipt requests of a room with an opaque error.
async fn send_pending(
    room_timeline: &RoomTimelineState,
    progress: &mut ReadProgress,
) -> HubResult<()> {
    let timeline = &room_timeline.timeline;
    let mut result = Ok(());
    if let Some(target) = progress.fully_read.pending().cloned() {
        match timeline
            .send_single_receipt(ReceiptType::FullyRead, target)
            .await
        {
            Ok(_) => progress.fully_read.sent = true,
            Err(error) => {
                result = Err(HubError::sdk("Failed to move the read marker", &error));
            }
        }
    }
    if let Some(target) = progress.read.pending().cloned() {
        match timeline
            .send_single_receipt(read_receipt_type(), target)
            .await
        {
            Ok(_) => progress.read.sent = true,
            Err(error) => {
                result = result.and(Err(HubError::sdk("Failed to send read receipt", &error)));
            }
        }
    }
    if progress.read.pending().is_none()
        && let Some(seen) = progress.settles_room_at.clone()
    {
        // A message that arrived meanwhile is still unread.
        if !is_newest_message(room_timeline, &seen).await {
            progress.settles_room_at = None;
        } else {
            let room = timeline.room();
            match settle_room_read(room, room.room_id().as_str(), Some(seen)).await {
                Ok(()) => progress.settles_room_at = None,
                Err(error) => result = result.and(Err(error)),
            }
        }
    }
    result
}

/// Sends what is pending and has the rest sent again once sync recovers.
async fn send_and_remember(
    room_timeline: &RoomTimelineState,
    progress: &mut ReadProgress,
) -> HubResult<()> {
    let result = send_pending(room_timeline, progress).await;
    let room = room_timeline.timeline.room();
    let room_id = room.room_id().as_str();
    if progress.is_pending() {
        remember_failed_read_progress(room_id, || room.state() == RoomState::Joined);
    } else {
        forget_failed_read_progress(room_id);
    }
    result
}

/// Moves the read marker and the read receipt up to `event_id`, the newest
/// message the user has seen, unless they already name it or a later event.
/// Once that is the room's newest message (`reached_latest`) and still is
/// when its receipt has been sent, the whole room counts as read. What fails
/// is sent again once sync recovers.
pub async fn mark_room_read_up_to(
    room_id: &str,
    event_id: &str,
    reached_latest: bool,
) -> HubResult<()> {
    let seen = OwnedEventId::try_from(event_id)
        .map_err(|error| HubError::sdk("Invalid event id", &error))?;
    let room_timeline = ensure_timeline(TimelineTarget::room(room_id)).await?;
    let progress = progress_of(room_id);
    // Held while sending, so that progress is sent in the order it was made.
    let mut progress = progress.lock().await;
    advance(&room_timeline, &mut progress, &seen, reached_latest).await;
    send_and_remember(&room_timeline, &mut progress).await
}

/// Sends again what [`mark_room_read_up_to`] failed to send.
pub(in crate::client) async fn resend_read_progress(room_id: &str) -> HubResult<()> {
    let room_timeline = ensure_timeline(TimelineTarget::room(room_id)).await?;
    let progress = progress_of(room_id);
    let mut progress = progress.lock().await;
    send_and_remember(&room_timeline, &mut progress).await
}

#[cfg(test)]
mod tests {
    use super::{ReadProgress, advance, send_and_remember, unloaded_unread_focus};
    use crate::client::{
        testing::homeserver::{
            OWN_USER_ID, ROOM_ID, Requests, Route, routed_client_with_room, text_event,
        },
        timeline::read_receipt_retries::has_failed_read_progress,
        timeline::snapshot,
        timeline::{RoomTimelineState, track_live_timeline_for_test},
    };
    use crate::error::HubResult;
    use matrix_sdk::{
        Room,
        ruma::{OwnedEventId, RoomId},
    };
    use serde_json::{Value, json};
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    fn event_id(event_id: &str) -> OwnedEventId {
        match OwnedEventId::try_from(event_id) {
            Ok(event_id) => event_id,
            Err(error) => panic!("invalid event id {event_id}: {error:?}"),
        }
    }

    fn other_message(id: u64) -> Value {
        let mut event = text_event(&format!("${id}"), &format!("message {id}"), id + 1);
        event["sender"] = json!("@other:localhost");
        event
    }

    fn other_messages(ids: impl IntoIterator<Item = u64>) -> Vec<Value> {
        ids.into_iter().map(other_message).collect()
    }

    fn fully_read(event_id: &str) -> Value {
        json!({ "type": "m.fully_read", "content": { "event_id": event_id } })
    }

    fn own_receipt(event_id: &str) -> Value {
        json!({
            "type": "m.receipt",
            "content": { event_id: { "m.read": { OWN_USER_ID: { "ts": 1, "thread_id": "main" } } } },
        })
    }

    fn accepting_receipts(line: &str) -> Option<Route> {
        (line.starts_with("POST") && line.contains("/receipt/")).then(|| Route::ok(json!({})))
    }

    async fn synced_room(
        timeline: Vec<Value>,
        ephemeral: Vec<Value>,
        room_account_data: Vec<Value>,
        routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
    ) -> (Room, Requests) {
        let (client, requests) =
            routed_client_with_room(timeline, ephemeral, room_account_data, routes).await;
        match RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        {
            Some(room) => (room, requests),
            None => panic!("the synced room is missing"),
        }
    }

    async fn submit(
        room_timeline: &RoomTimelineState,
        progress: &mut ReadProgress,
        seen: &str,
        reached_latest: bool,
    ) -> HubResult<()> {
        advance(room_timeline, progress, &event_id(seen), reached_latest).await;
        send_and_remember(room_timeline, progress).await
    }

    fn fully_read_targets(requests: &Requests) -> Vec<String> {
        receipt_targets(requests, "m.fully_read")
    }

    fn read_receipt_targets(requests: &Requests) -> Vec<String> {
        receipt_targets(requests, "m.read")
    }

    /// The events receipts of `receipt_type` were sent for, in order.
    fn receipt_targets(requests: &Requests, receipt_type: &str) -> Vec<String> {
        let fragment = format!("/receipt/{receipt_type}/");
        requests
            .beyond_sync()
            .iter()
            .filter_map(|line| {
                let (_, rest) = line.split_once(&fragment)?;
                let target = rest.split([' ', '?']).next()?;
                Some(target.replace("%24", "$"))
            })
            .collect()
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_message_arriving_after_the_newest_one_seen_stays_unread() {
        let (room, requests) = synced_room(
            other_messages(0..4),
            Vec::new(),
            vec![fully_read("$0")],
            accepting_receipts,
        )
        .await;
        let room_timeline = track_live_timeline_for_test(&room).await;
        let mut progress = ReadProgress::default();

        // The viewport saw $2 as the newest message, but $3 arrived since.
        let sent = submit(&room_timeline, &mut progress, "$2", true).await;

        assert!(sent.is_ok(), "{sent:?}");
        assert_eq!(read_receipt_targets(&requests), ["$2"]);
        assert_eq!(fully_read_targets(&requests), ["$2"]);
        assert_eq!(progress.settles_room_at, None);

        let sent = submit(&room_timeline, &mut progress, "$3", true).await;

        assert!(sent.is_ok(), "{sent:?}");
        assert_eq!(read_receipt_targets(&requests), ["$2", "$3"]);
        assert_eq!(fully_read_targets(&requests), ["$2", "$3"]);
        assert_eq!(progress.settles_room_at, None);
        assert!(!progress.is_pending());
    }

    #[tokio::test(flavor = "current_thread")]
    async fn the_read_marker_only_moves_to_events_placed_after_the_one_it_names() {
        let (room, requests) = synced_room(
            other_messages(80..101),
            vec![own_receipt("$90")],
            vec![fully_read("$90")],
            accepting_receipts,
        )
        .await;
        let room_timeline = track_live_timeline_for_test(&room).await;
        let mut progress = ReadProgress::default();

        // Seen in a focused timeline the live one does not overlap.
        let _ = submit(&room_timeline, &mut progress, "$10", false).await;
        let _ = submit(&room_timeline, &mut progress, "$85", false).await;
        assert!(fully_read_targets(&requests).is_empty());

        let _ = submit(&room_timeline, &mut progress, "$95", false).await;
        // Behind what was just sent, though the synced marker still names $90.
        let _ = submit(&room_timeline, &mut progress, "$92", false).await;

        assert_eq!(fully_read_targets(&requests), ["$95"]);
        assert_eq!(read_receipt_targets(&requests), ["$95"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_read_marker_that_cannot_be_placed_stays_unless_the_newest_message_was_seen() {
        let (room, requests) = synced_room(
            other_messages(80..101),
            Vec::new(),
            vec![fully_read("$40")],
            accepting_receipts,
        )
        .await;
        let room_timeline = track_live_timeline_for_test(&room).await;
        let mut progress = ReadProgress::default();

        let _ = submit(&room_timeline, &mut progress, "$10", false).await;
        let _ = submit(&room_timeline, &mut progress, "$85", false).await;
        assert!(fully_read_targets(&requests).is_empty());

        let _ = submit(&room_timeline, &mut progress, "$100", true).await;

        assert_eq!(fully_read_targets(&requests), ["$100"]);
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_read_marker_that_failed_is_sent_again_with_the_same_event() {
        let read_marker_requests = Arc::new(AtomicUsize::new(0));
        let counted = read_marker_requests.clone();
        let (room, requests) = synced_room(
            other_messages(0..4),
            Vec::new(),
            vec![fully_read("$0")],
            move |line| {
                if line.contains("/receipt/m.fully_read/")
                    && counted.fetch_add(1, Ordering::SeqCst) == 0
                {
                    return Some(Route {
                        status: "400 Bad Request",
                        body: json!({ "errcode": "M_UNKNOWN", "error": "no" }).to_string(),
                        delay: std::time::Duration::ZERO,
                    });
                }
                accepting_receipts(line)
            },
        )
        .await;
        let room_timeline = track_live_timeline_for_test(&room).await;
        let mut progress = ReadProgress::default();

        let sent = submit(&room_timeline, &mut progress, "$2", false).await;

        assert!(sent.is_err());
        assert_eq!(read_receipt_targets(&requests), ["$2"]);
        assert!(progress.is_pending());
        assert!(has_failed_read_progress(ROOM_ID));

        // As the retry worker does once sync recovers.
        let resent = send_and_remember(&room_timeline, &mut progress).await;

        assert!(resent.is_ok(), "{resent:?}");
        assert_eq!(fully_read_targets(&requests), ["$2", "$2"]);
        assert_eq!(read_receipt_targets(&requests), ["$2"]);
        assert!(!progress.is_pending());
        assert!(!has_failed_read_progress(ROOM_ID));
    }

    fn reaction(id: &str, to: &str, timestamp: u64) -> Value {
        json!({
            "type": "m.reaction",
            "sender": "@other:localhost",
            "event_id": id,
            "origin_server_ts": timestamp,
            "content": { "m.relates_to": { "rel_type": "m.annotation", "event_id": to, "key": "👍" } },
        })
    }

    fn thread_reply(id: &str, root: &str, timestamp: u64) -> Value {
        json!({
            "type": "m.room.message",
            "sender": "@other:localhost",
            "event_id": id,
            "origin_server_ts": timestamp,
            "content": {
                "msgtype": "m.text",
                "body": "in thread",
                "m.relates_to": { "rel_type": "m.thread", "event_id": root },
            },
        })
    }

    async fn snapshot_read_marker(room: &Room) -> Option<String> {
        let _room_timeline = track_live_timeline_for_test(room).await;
        let snapshot = snapshot::current(ROOM_ID)?;
        let index = snapshot.read_marker_index?;
        let encoded = String::from_utf8_lossy(&snapshot.items[index].encoded).to_string();
        Some(encoded)
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_read_marker_on_a_reaction_points_at_the_next_message() {
        let mut timeline = other_messages(0..2);
        timeline.push(reaction("$r", "$1", 3));
        timeline.extend(other_messages(2..4).into_iter().map(|mut event| {
            event["origin_server_ts"] = json!(event["origin_server_ts"].as_u64().unwrap_or(0) + 10);
            event
        }));
        let (room, _requests) = synced_room(
            timeline,
            Vec::new(),
            vec![fully_read("$r")],
            accepting_receipts,
        )
        .await;

        let marked = snapshot_read_marker(&room).await;

        assert!(marked.is_some_and(|encoded| encoded.contains("message 2")));
        let focus = unloaded_unread_focus(&room).await;
        assert!(matches!(focus, Ok(None)), "{focus:?}");
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_read_marker_on_an_in_thread_reply_points_at_the_next_message_of_the_room() {
        let mut timeline = other_messages(0..2);
        timeline.push(thread_reply("$t", "$1", 3));
        let mut later = other_message(2);
        later["origin_server_ts"] = json!(20);
        timeline.push(later);
        let (room, _requests) = synced_room(
            timeline,
            Vec::new(),
            vec![fully_read("$t")],
            accepting_receipts,
        )
        .await;

        let marked = snapshot_read_marker(&room).await;

        assert!(marked.is_some_and(|encoded| encoded.contains("message 2")));
    }

    #[tokio::test(flavor = "current_thread")]
    async fn an_unloaded_in_thread_read_marker_opens_at_the_next_event_of_the_room() {
        let context = json!({
            "event": thread_reply("$t", "$root", 1),
            "events_before": [],
            "events_after": [thread_reply("$t2", "$root", 2), other_message(3)],
            "start": "before",
            "end": "after",
            "state": [],
        });
        let (room, _requests) = synced_room(
            other_messages(50..52),
            Vec::new(),
            vec![fully_read("$t")],
            move |line| {
                (line.starts_with("GET") && line.contains("/context/"))
                    .then(|| Route::ok(context.clone()))
            },
        )
        .await;
        let _room_timeline = track_live_timeline_for_test(&room).await;

        let focus = unloaded_unread_focus(&room).await;

        assert!(
            matches!(&focus, Ok(Some(event_id)) if event_id == "$3"),
            "{focus:?}"
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_room_its_receipts_count_as_read_has_no_read_marker() {
        let (room, _requests) = synced_room(
            other_messages(0..6),
            vec![own_receipt("$5")],
            vec![fully_read("$2")],
            accepting_receipts,
        )
        .await;

        assert_eq!(snapshot_read_marker(&room).await, None);
    }
}
