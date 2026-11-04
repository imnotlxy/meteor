//! Rebuilding a live timeline after its event cache is cleared, and loading back what it showed.

use super::{
    RoomTimelineState, TimelineTarget,
    pagination::paginate_backwards_once,
    registry::{
        ROOM_TIMELINES, RoomTimelineEntry, TimelineCreation, is_current_timeline, settle_creation,
        settled_timeline, timeline_session_ended,
    },
    reply_details::awaiting_timeline_reply_details,
    tracking::{Tracking, build_timeline, track_timeline},
};
use crate::client::rooms::lookup::known_room;
use crate::client::session::registry;
use crate::client::{
    session::lifecycle::current_client, session::sync::subscribe_to_sync_recoveries,
};
use crate::dto::ChatMessageData;
use crate::error::HubResult;
use eyeball_im::VectorDiff;
use futures_util::{
    StreamExt,
    future::{BoxFuture, FutureExt},
    stream::{self, BoxStream},
};
use matrix_sdk::{Client, Room, event_cache::RoomEventCacheUpdate, ruma::OwnedEventId};
use matrix_sdk_ui::timeline::Timeline;
use std::{
    collections::{HashMap, HashSet},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};
use tokio::sync::broadcast::error::RecvError;
use tokio_util::sync::CancellationToken;

/// Message ids a rebuilt timeline takes over from the one it replaces, so Dart
/// sees the messages it already shows, with their layout and scroll position,
/// rather than new ones. The rebuilt timeline's own ids carry a prefix of
/// their own and cannot collide with these.
#[derive(Default)]
pub(super) struct InheritedMessageIds {
    by_event_id: HashMap<String, String>,
    by_transaction_id: HashMap<String, String>,
}

impl InheritedMessageIds {
    pub(super) fn of(messages: &[ChatMessageData]) -> Self {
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

    pub(super) fn is_empty(&self) -> bool {
        self.by_event_id.is_empty() && self.by_transaction_id.is_empty()
    }

    pub(super) fn apply(&self, mut message: ChatMessageData) -> ChatMessageData {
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

/// History a rebuilt timeline shows ahead of its own items. The cleared event
/// cache it was built from only holds its last chunk, and dropping what the
/// stale timeline showed would cost Dart the scroll position and the history
/// the user paginated through. Carried messages stay until the timeline
/// paginates back to them (or past them) itself; once none is left, the
/// carried history is released for good.
#[derive(Default)]
pub(super) struct CarriedHistory {
    messages: Mutex<Option<Vec<ChatMessageData>>>,
    /// The carried history goes back to the start of the room (or thread).
    pub(super) reaches_start: bool,
}

impl CarriedHistory {
    /// Local echoes are left out: the send queue hands them to the rebuilt
    /// timeline itself.
    pub(super) fn of(shown: Vec<ChatMessageData>, reaches_start: bool) -> Self {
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

    pub(super) fn is_carrying(&self) -> bool {
        self.lock().is_some()
    }

    pub(super) fn release(&self) {
        self.lock().take();
    }

    /// The carried messages to show ahead of the timeline's own `messages`:
    /// those older than the oldest of `messages` that was carried too, or all
    /// of them if the timeline holds none of the carried ones yet, as when
    /// everything it holds is newer.
    pub(super) fn prefix(&self, messages: &[ChatMessageData]) -> Vec<ChatMessageData> {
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

/// Yields whenever the event cache behind a live timeline drops its loaded
/// events, as a limited sync after reconnecting does. Focused timelines don't
/// follow the event cache.
pub(super) async fn subscribe_to_event_cache_clears(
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
pub(super) fn rebuild_live_timeline(
    room_id: String,
    thread_root_event_id: Option<String>,
    stale_timeline: Arc<Timeline>,
    shown: Vec<ChatMessageData>,
) -> BoxFuture<'static, ()> {
    rebuild_timeline(
        OwnedTarget {
            room_id,
            thread_root_event_id,
            focused_event_id: None,
        },
        stale_timeline,
        shown,
    )
}

/// A [`TimelineTarget`] that outlives the command that named it.
#[derive(Clone)]
pub(super) struct OwnedTarget {
    pub(super) room_id: String,
    pub(super) thread_root_event_id: Option<String>,
    pub(super) focused_event_id: Option<String>,
}

impl OwnedTarget {
    fn target(&self) -> TimelineTarget<'_> {
        TimelineTarget {
            room_id: &self.room_id,
            thread_root_event_id: self.thread_root_event_id.as_deref(),
            focused_event_id: self.focused_event_id.as_deref(),
        }
    }
}

/// Replaces `stale_timeline` under `target`'s key with one built afresh, the
/// way [`rebuild_live_timeline`] does; a focused timeline is loaded around its
/// event again. Completes once the new timeline is in place.
pub(super) fn rebuild_timeline(
    owned_target: OwnedTarget,
    stale_timeline: Arc<Timeline>,
    shown: Vec<ChatMessageData>,
) -> BoxFuture<'static, ()> {
    async move {
        let target = owned_target.target();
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
            let room_timelines = ROOM_TIMELINES.current();
            let mut timelines = room_timelines.write().await;
            if !matches!(
                timelines.get(&key),
                Some(RoomTimelineEntry::Ready(current)) if Arc::ptr_eq(current, &stale)
            ) {
                return;
            }
            let creation = recreate_timeline(
                client.clone(),
                owned_target.clone(),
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
            // Returns once the rebuilt timeline is in place, which whoever
            // waits for the rebuild relies on; loading back what it carries
            // may take until the network is back.
            Ok(rebuilt) => {
                crate::client::session::registry::spawn(async move {
                    fill_carried_history(&key, &rebuilt).await
                });
            }
            // Dart learns that what it paginated no longer holds; its next
            // page opens the timeline afresh.
            Err(_) if !cancelled.is_cancelled() => {
                crate::ffi::events::timeline_reset(&registry::running(), &key);
            }
            Err(_) => {}
        }
    }
    .boxed()
}

/// What the timeline being replaced showed.
struct ShownHistory {
    messages: Vec<ChatMessageData>,
    reaches_start: bool,
}

/// Process-wide so that no two rebuilt timelines, of whichever session,
/// share an internal id prefix.
static REBUILT_TIMELINES: AtomicU64 = AtomicU64::new(0);

async fn recreate_timeline(
    client: Arc<Client>,
    owned_target: OwnedTarget,
    shown: ShownHistory,
    cancelled: Arc<CancellationToken>,
) -> HubResult<Arc<RoomTimelineState>> {
    let target = owned_target.target();
    let room = known_room(&client, target.room_id)?;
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
pub(super) async fn backfill_carried_history(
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
                crate::ffi::events::timeline_history_gap(
                    &registry::running(),
                    key,
                    true,
                    reached_start,
                );
                return;
            }
            Err(_) => {
                crate::ffi::events::timeline_history_gap(&registry::running(), key, false, false)
            }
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
