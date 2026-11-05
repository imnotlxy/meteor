//! Building an SDK timeline and mirroring it into the published snapshot.

use super::{
    RoomTimelineState, ShownMessages, TimelineTarget,
    decryption::{download_missing_room_keys, timeline_items_to_unable_to_decrypt_session_ids},
    diffs::{
        MessageProjection, apply_timeline_diffs, read_marker_message_index, timeline_diff_items,
        timeline_items_to_chat_messages,
    },
    reconnect::{
        CarriedHistory, InheritedMessageIds, rebuild_live_timeline, subscribe_to_event_cache_clears,
    },
};
use crate::client::rooms::lookup::known_room;
use crate::client::session::registry::spawn;
use crate::client::{
    media::streamed_upload::{pending_messages, subscribe_to_pending_echoes},
    messages::pinned::{self, pinned_event_id_set},
    messages::poll_outcomes::{PollWatch, resolve_poll_outcomes},
    messages::reaction_shortcodes::{
        resolve_reaction_shortcodes, subscribe_to_resolved_shortcodes,
    },
    messages::redactions::resolve_redactions,
    messages::send_queue::{is_send_queue_paused, subscribe_to_send_queue_pause_changes},
    messages::spoilers::LocalEchoLease,
    rooms::knock_requests,
    rooms::list::push_room_summary_update,
    timeline::backwards_pagination::BackwardsPagination,
    timeline::handled_events::HandledEvents,
    timeline::highlights::{Highlights, subscribe_to_push_rule_changes},
    timeline::projection::room_message_permissions,
    timeline::read_markers::{
        ReadMarkerAnchor, fully_read_event_id, has_unread_messages, subscribe_to_fully_read_moves,
    },
    timeline::snapshot::{MessageListDiff, SnapshotItems},
};
use crate::dto::ChatMessageData;
use crate::error::{HubError, HubResult};
use futures_util::{
    StreamExt,
    stream::{self, BoxStream},
};
use matrix_sdk::{
    Client,
    ruma::{OwnedEventId, OwnedUserId, RoomId},
};
use matrix_sdk_ui::timeline::{Timeline, TimelineReadReceiptTracking, TimelineUniqueId};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use tokio::sync::{RwLock, mpsc, oneshot};
use tokio_util::sync::CancellationToken;

/// An SDK timeline with what its event filter saw.
pub(super) struct BuiltTimeline {
    pub(super) timeline: Arc<Timeline>,
    pub(super) handled_events: Arc<HandledEvents>,
    pub(super) local_echoes: LocalEchoLease,
}

impl BuiltTimeline {
    async fn build(
        room_id: &RoomId,
        builder: matrix_sdk_ui::timeline::TimelineBuilder,
    ) -> Result<Self, matrix_sdk_ui::timeline::Error> {
        // Taken first: building loads the queued local echoes.
        let local_echoes = LocalEchoLease::acquire(room_id);
        let handled_events = Arc::new(HandledEvents::new());
        let timeline = builder
            .event_filter(handled_events.filter())
            .build()
            .await?;
        Ok(Self {
            timeline: Arc::new(timeline),
            handled_events,
            local_echoes,
        })
    }
}

pub(super) async fn build_timeline(
    client: &Client,
    target: TimelineTarget<'_>,
    internal_id_prefix: Option<String>,
) -> HubResult<BuiltTimeline> {
    let room = known_room(client, target.room_id)?;
    let mut builder = matrix_sdk_ui::timeline::RoomExt::timeline_builder(&room)
        .with_focus(target.focus()?)
        .track_read_marker_and_receipts(TimelineReadReceiptTracking::MessageLikeEvents);
    if let Some(prefix) = internal_id_prefix {
        builder = builder.with_internal_id_prefix(prefix);
    }
    BuiltTimeline::build(room.room_id(), builder)
        .await
        .map_err(|error| HubError::sdk("Could not load the timeline", &error))
}

#[cfg(test)]
pub(in crate::client) async fn track_live_timeline_for_test(
    room: &matrix_sdk::Room,
) -> Arc<RoomTimelineState> {
    let built = match BuiltTimeline::build(
        room.room_id(),
        matrix_sdk_ui::timeline::RoomExt::timeline_builder(room),
    )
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
pub(super) async fn rehome_timeline(
    room_timeline: &RoomTimelineState,
    target: TimelineTarget<'_>,
) -> Arc<RoomTimelineState> {
    let built = BuiltTimeline {
        timeline: room_timeline.timeline.clone(),
        handled_events: room_timeline.handled_events.clone(),
        local_echoes: LocalEchoLease::acquire(room_timeline.timeline.room().room_id()),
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

/// How [`track_timeline`] takes over from what came before it.
#[derive(Default)]
pub(super) struct Tracking {
    pub(super) inherited_ids: InheritedMessageIds,
    pub(super) carried: CarriedHistory,
    /// Event cache clears followed since before the timeline was built, so
    /// none slips by between building and tracking it.
    pub(super) clears: Option<BoxStream<'static, ()>>,
    /// Closes the timeline once set, so it publishes no snapshot.
    pub(super) cancelled: Option<Arc<CancellationToken>>,
    /// Takes over from another instance under the same key.
    pub(super) replaces: bool,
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

/// Keeps a timeline's snapshot's read marker on its oldest unread message.
struct ReadMarkerTracking {
    room: matrix_sdk::Room,
    focused_event_id: Option<OwnedEventId>,
    own_user_id: OwnedUserId,
    anchor: ReadMarkerAnchor,
}

impl ReadMarkerTracking {
    /// Places the read marker behind the `prefix_len` carried messages.
    /// Returns whether it moved. A room without unread messages has none,
    /// even with an old `m.fully_read` event loaded: its receipts may have
    /// been moved on by a client that only sends those.
    async fn update(
        &mut self,
        snapshot_items: &mut SnapshotItems,
        items: &[Arc<matrix_sdk_ui::timeline::TimelineItem>],
        prefix_len: usize,
    ) -> bool {
        let index = if has_unread_messages(&self.room) {
            // Boxed: the event cache reads it awaits are large futures that,
            // nested in the tracking loop, overflow the hub thread's stack.
            Box::pin(
                self.anchor
                    .boundary(&self.room, self.focused_event_id.as_deref(), items),
            )
            .await
            .and_then(|boundary| read_marker_message_index(items, &boundary, &self.own_user_id))
        } else {
            None
        };
        snapshot_items.set_read_marker(index.map(|index| prefix_len + index))
    }
}

/// Mirrors the timeline into `ChatMessageData` and publishes it as the
/// snapshot of `target`'s key whenever it changes.
pub(super) async fn track_timeline(
    built: BuiltTimeline,
    target: TimelineTarget<'_>,
    tracking: Tracking,
) -> Arc<RoomTimelineState> {
    let BuiltTimeline {
        timeline,
        handled_events,
        local_echoes,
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
    // Threads have no read marker of their own. Followed from before it is
    // read, so no move slips by.
    let follows_read_marker = target.thread_root_event_id.is_none();
    let mut fully_read_moves = if follows_read_marker {
        subscribe_to_fully_read_moves(&room).await
    } else {
        stream::pending().boxed()
    };
    let mut read_marker = ReadMarkerTracking {
        room: room.clone(),
        focused_event_id: target
            .focused_event_id
            .and_then(|event_id| OwnedEventId::try_from(event_id).ok()),
        own_user_id: room.own_user_id().to_owned(),
        anchor: ReadMarkerAnchor::new(if follows_read_marker {
            fully_read_event_id(&room).await
        } else {
            None
        }),
    };
    let mut resolved_shortcodes = subscribe_to_resolved_shortcodes(room.room_id());
    resolve_reaction_shortcodes(&room, items.iter().map(AsRef::as_ref), &closed);
    resolve_redactions(&room, items.iter().map(AsRef::as_ref)).await;
    let mut poll_watch = PollWatch::subscribe(&room).await;
    resolve_poll_outcomes(&room, items.iter().map(AsRef::as_ref), [], &mut poll_watch).await;
    let mut push_rule_changes = subscribe_to_push_rule_changes(&room);
    let mut highlights = Highlights::default();
    highlights.follow_context(&room, &items).await;
    let initial_messages = timeline_items_to_chat_messages(
        &items,
        &MessageProjection {
            permissions,
            own_user_id: &own_user_id,
            pinned_event_ids: &pinned_event_ids,
            send_queue_paused,
            inherited_ids: &inherited_ids,
            highlights: &highlights,
        },
    );
    let initial_prefix = carried.prefix(&initial_messages);
    let initial_prefix_len = initial_prefix.len();
    let initial_shown = ShownMessages::new(initial_prefix, initial_messages);
    let mut snapshot_items = if inherited_ids.is_empty() {
        SnapshotItems::from_messages(&initial_shown)
    } else {
        SnapshotItems::continuing(&key, &initial_shown)
    };
    read_marker
        .update(&mut snapshot_items, &items, initial_prefix_len)
        .await;
    // Only live timelines end where a new message goes.
    let shows_pending_echoes = target.focused_event_id.is_none();
    let mut pending_echoes = subscribe_to_pending_echoes();
    if shows_pending_echoes {
        snapshot_items.set_pending(&pending_messages(
            &pending_echoes.borrow_and_update(),
            room.room_id(),
            target.thread_root_event_id,
        ));
    }
    snapshot_items.publish(&key, &closed, replaces);
    let messages = Arc::new(RwLock::new(initial_shown));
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
            // Push rules, the user's display name and power levels decide
            // what highlights; only these arms can bring a change of them.
            let mut push_context_may_differ = false;
            let diffs = tokio::select! {
                // Biased so a flush is answered only once every diff that is
                // already waiting has been applied, and so a clear is seen
                // before the diffs the timeline derives from it.
                biased;
                Some(()) = event_cache_clears.next() => {
                    let shown = stream_messages.read().await.to_vec();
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
                Ok(()) = pending_echoes.changed(), if shows_pending_echoes => {
                    let pending = pending_messages(
                        &pending_echoes.borrow_and_update(),
                        stream_room.room_id(),
                        stream_thread_root_event_id.as_deref(),
                    );
                    if snapshot_items.set_pending(&pending) {
                        snapshot_items.publish(&stream_key, &stream_closed, false);
                    }
                    continue;
                }
                Some(moved) = fully_read_moves.next() => {
                    read_marker.anchor.move_to(match moved {
                        Some(event_id) => Some(event_id),
                        None => fully_read_event_id(&stream_room).await,
                    });
                    let prefix_len = stream_messages.read().await.carried_len();
                    let marker_moved =
                        read_marker.update(&mut snapshot_items, &items, prefix_len).await;
                    if marker_moved {
                        snapshot_items.publish(&stream_key, &stream_closed, false);
                    }
                    continue;
                }
                diffs = timeline_stream.next() => match diffs {
                    Some(diffs) => diffs,
                    None => break,
                },
                room_info = room_info_stream.next() => {
                    if room_info.is_none() {
                        break;
                    }
                    push_context_may_differ = true;
                    Vec::new()
                }
                Some(()) = push_rule_changes.next() => {
                    push_context_may_differ = true;
                    Vec::new()
                }
                pause_change = send_queue_pause_changes.changed() => {
                    if pause_change.is_err() {
                        break;
                    }
                    // Every room's queue reports here; only this room's
                    // pause changes what this timeline shows.
                    if is_send_queue_paused(&stream_room) == send_queue_paused {
                        continue;
                    }
                    Vec::new()
                }
                () = poll_watch.changed() => Vec::new(),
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
                    let (changed, prefix_len) = {
                        let mut shown = stream_messages.write().await;
                        let (mut prefix, messages) = shown.split();
                        let changed = update_snapshot(
                            &mut snapshot_items,
                            &stream_carried,
                            &mut prefix,
                            &messages,
                            &[],
                        );
                        let prefix_len = prefix.len();
                        shown.join(prefix, messages);
                        (changed, prefix_len)
                    };
                    let marker_moved =
                        read_marker.update(&mut snapshot_items, &items, prefix_len).await;
                    let changed = changed || marker_moved;
                    if changed {
                        snapshot_items.publish(&stream_key, &stream_closed, false);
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
            let recounted_polls = resolve_poll_outcomes(
                &stream_room,
                items.iter().map(AsRef::as_ref),
                timeline_diff_items(&diffs),
                &mut poll_watch,
            )
            .await;
            let highlights_changed =
                push_context_may_differ && highlights.follow_context(&stream_room, &items).await;
            highlights.evaluate(timeline_diff_items(&diffs)).await;
            let needs_reprojection = std::mem::take(&mut shortcodes_resolved)
                || highlights_changed
                || next_permissions != permissions
                || next_pinned_event_ids != pinned_event_ids
                || next_send_queue_paused != send_queue_paused
                || items.iter().any(|item| {
                    item.as_event()
                        .and_then(|event| event.event_id())
                        .is_some_and(|event_id| {
                            resolved_redactions.contains(event_id)
                                || recounted_polls.contains(event_id)
                        })
                });
            permissions = next_permissions;
            pinned_event_ids = next_pinned_event_ids;
            send_queue_paused = next_send_queue_paused;
            if diffs.is_empty() && !needs_reprojection {
                // Room info changes, such as the unread count dropping as
                // receipts sync, move the read marker without a diff.
                let prefix_len = stream_messages.read().await.carried_len();
                if read_marker
                    .update(&mut snapshot_items, &items, prefix_len)
                    .await
                {
                    snapshot_items.publish(&stream_key, &stream_closed, false);
                }
                continue;
            }
            resolve_reaction_shortcodes(&stream_room, timeline_diff_items(&diffs), &stream_closed);
            let (messages_changed, prefix_len) = {
                let mut shown = stream_messages.write().await;
                let (mut prefix, mut messages) = shown.split();
                let projection = MessageProjection {
                    permissions,
                    own_user_id: &stream_own_user_id,
                    pinned_event_ids: &pinned_event_ids,
                    send_queue_paused,
                    inherited_ids: &inherited_ids,
                    highlights: &highlights,
                };
                let mut message_diffs =
                    apply_timeline_diffs(&mut items, &mut messages, diffs, &projection);
                if needs_reprojection {
                    let reprojected = timeline_items_to_chat_messages(&items, &projection);
                    if reprojected != messages {
                        messages = reprojected.clone();
                        message_diffs = vec![MessageListDiff::Reset(reprojected)];
                    }
                }
                let changed = update_snapshot(
                    &mut snapshot_items,
                    &stream_carried,
                    &mut prefix,
                    &messages,
                    &message_diffs,
                );
                let prefix_len = prefix.len();
                shown.join(prefix, messages);
                (changed, prefix_len)
            };
            let marker_moved = read_marker
                .update(&mut snapshot_items, &items, prefix_len)
                .await;
            let snapshot_changed = messages_changed || marker_moved;
            {
                let mut unable_to_decrypt_session_ids =
                    stream_unable_to_decrypt_session_ids.write().await;
                *unable_to_decrypt_session_ids =
                    timeline_items_to_unable_to_decrypt_session_ids(&items);
            }

            if snapshot_changed {
                snapshot_items.publish(&stream_key, &stream_closed, false);
            }

            if is_live_main {
                push_room_summary_update(&stream_room_id).await;
            }
        }
    });

    let has_unable_to_decrypt_messages = !unable_to_decrypt_session_ids.read().await.is_empty();
    let pinned_messages = pinned::PinnedMessagesCache::default();
    let pinned_messages_subscription = is_live_main.then(|| {
        pinned::spawn_pinned_messages_task(room.clone(), messages.clone(), pinned_messages.clone())
    });
    let knock_requests_follower =
        is_live_main.then(|| knock_requests::follow_room_knock_requests(&room));
    let room_timeline = Arc::new(RoomTimelineState {
        timeline,
        handled_events,
        _local_echoes: local_echoes,
        closed,
        messages,
        unable_to_decrypt_session_ids,
        room_key_downloads: super::rerun::RerunGate::default(),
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
        forwards_pagination: tokio::sync::Mutex::new(()),
        pinned_messages,
        subscription,
        pinned_messages_subscription,
        knock_requests_follower: std::sync::Mutex::new(knock_requests_follower),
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

#[cfg(test)]
mod tests {
    use super::track_live_timeline_for_test;
    use crate::client::{
        messages::spoilers::may_show_local_echoes,
        testing::homeserver::{ROOM_ID, synced_client, text_event},
    };
    use matrix_sdk::ruma::RoomId;
    use serde_json::json;

    #[tokio::test(flavor = "current_thread")]
    async fn a_timeline_may_show_local_echoes_of_its_room_until_it_is_dropped() {
        let client = synced_client(
            vec![text_event("$a", "a", 1)],
            || json!({ "chunk": [], "start": "p0" }),
        )
        .await;
        let Some(room) = RoomId::parse(ROOM_ID)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
        else {
            panic!("the synced room is missing");
        };
        assert!(!may_show_local_echoes(room.room_id()));

        let room_timeline = track_live_timeline_for_test(&room).await;
        assert!(may_show_local_echoes(room.room_id()));

        drop(room_timeline);
        assert!(!may_show_local_echoes(room.room_id()));
    }
}
