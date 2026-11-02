//! Backwards and forwards pagination.

use super::{
    RoomTimelineState, TimelineTarget,
    reconnect::backfill_carried_history,
    registry::{ensure_timeline, is_replaced_timeline, timeline_closed, try_ensure_timeline},
};
use crate::client::session::check_issuing_session;
use crate::error::{HubError, HubResult};
use std::sync::atomic::Ordering;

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
pub(in crate::client) async fn paginate_backwards_once(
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

fn closed_timeline_error() -> HubError {
    match check_issuing_session() {
        Err(session_ended) => session_ended,
        Ok(()) => timeline_closed(),
    }
}

/// Returns whether the newest event of the room (or thread) has been reached,
/// which is always the case for live timelines. A call made while another is
/// in flight waits for it, then loads the page after the one it loaded.
pub async fn load_next_room_messages(target: TimelineTarget<'_>, limit: u32) -> HubResult<bool> {
    let room_timeline = try_ensure_timeline(target).await?;
    // Closing the timeline ends the calls queued on it as well as the one in
    // flight, so none of them waits on or pages a timeline nobody shows.
    let closed = room_timeline.closed.clone();
    let _in_flight = tokio::select! {
        biased;
        () = closed.cancelled() => return Err(closed_timeline_error()),
        in_flight = room_timeline.forwards_pagination.lock() => in_flight,
    };
    if room_timeline.reached_end.load(Ordering::Acquire) {
        return Ok(true);
    }

    let event_limit = limit.clamp(1, 100) as u16;
    let reached_end = tokio::select! {
        biased;
        () = closed.cancelled() => return Err(closed_timeline_error()),
        reached_end = room_timeline.timeline.paginate_forwards(event_limit) => reached_end,
    }
    .map_err(|error| HubError::sdk("Failed to load newer messages", &error))?;
    if reached_end {
        room_timeline.reached_end.store(true, Ordering::Release);
    }
    Ok(reached_end)
}

#[cfg(test)]
mod tests {
    use super::load_next_room_messages;
    use crate::client::{
        session::{MAIN_SESSION_TESTS, replace_client_for_tests},
        test_homeserver::{Route, routed_client, text_event},
        timeline::{TimelineTarget, remove_room_timeline, try_ensure_timeline},
    };
    use serde_json::json;
    use std::{sync::Arc, time::Duration};

    const ROOM: &str = "!forwards:localhost";
    /// Keeps the first page in flight while the second call is made.
    const SLOW: Duration = Duration::from_millis(600);

    #[tokio::test]
    async fn a_concurrent_forwards_pagination_loads_the_next_page() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, requests) = routed_client(ROOM, |line| {
            if line.contains("/context/") {
                return Some(Route::ok(json!({
                    "event": text_event("$focused", "Focused", 100),
                    "events_before": [],
                    "events_after": [],
                    "start": "b0",
                    "end": "f0",
                    "state": [],
                })));
            }
            if !line.contains("/messages") || !line.contains("dir=f") {
                return None;
            }
            if line.contains("from=f0") {
                let mut route = Route::ok(json!({
                    "chunk": [text_event("$after", "After", 101)],
                    "start": "f0",
                    "end": "f1",
                }));
                route.delay = SLOW;
                return Some(route);
            }
            Some(Route::ok(json!({ "chunk": [], "start": "f1" })))
        })
        .await;
        replace_client_for_tests(Some(Arc::new(client))).await;
        let target = TimelineTarget {
            room_id: ROOM,
            thread_root_event_id: None,
            focused_event_id: Some("$focused"),
        };
        if let Err(error) = try_ensure_timeline(target).await {
            panic!("opening the focused timeline failed: {error:?}");
        }

        let first = tokio::spawn(load_next_room_messages(target, 20));
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while !requests
            .beyond_sync()
            .iter()
            .any(|line| line.contains("from=f0"))
        {
            assert!(tokio::time::Instant::now() < deadline, "no first page");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let second = load_next_room_messages(target, 20).await;
        let first = first.await;

        remove_room_timeline(ROOM).await;
        replace_client_for_tests(None).await;
        assert!(matches!(first, Ok(Ok(false))), "{first:?}");
        assert!(matches!(second, Ok(true)), "{second:?}");
    }

    #[tokio::test]
    async fn closing_a_focused_timeline_ends_its_forwards_paginations() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, requests) = routed_client(ROOM, |line| {
            if line.contains("/context/") {
                return Some(Route::ok(json!({
                    "event": text_event("$focused", "Focused", 100),
                    "events_before": [],
                    "events_after": [],
                    "start": "b0",
                    "end": "f0",
                    "state": [],
                })));
            }
            if !line.contains("/messages") || !line.contains("dir=f") {
                return None;
            }
            let mut route = Route::ok(json!({ "chunk": [], "start": "f0" }));
            // Longer than the test may run: only closing ends the wait.
            route.delay = Duration::from_secs(60);
            Some(route)
        })
        .await;
        replace_client_for_tests(Some(Arc::new(client))).await;
        let target = TimelineTarget {
            room_id: ROOM,
            thread_root_event_id: None,
            focused_event_id: Some("$focused"),
        };
        if let Err(error) = try_ensure_timeline(target).await {
            panic!("opening the focused timeline failed: {error:?}");
        }

        let in_flight = tokio::spawn(load_next_room_messages(target, 20));
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while !requests
            .beyond_sync()
            .iter()
            .any(|line| line.contains("from=f0"))
        {
            assert!(tokio::time::Instant::now() < deadline, "no first page");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let queued = tokio::spawn(load_next_room_messages(target, 20));
        tokio::task::yield_now().await;

        remove_room_timeline(ROOM).await;
        let in_flight = tokio::time::timeout(Duration::from_secs(10), in_flight).await;
        let queued = tokio::time::timeout(Duration::from_secs(10), queued).await;
        replace_client_for_tests(None).await;
        assert!(matches!(in_flight, Ok(Ok(Err(_)))), "{in_flight:?}");
        assert!(matches!(queued, Ok(Ok(Err(_)))), "{queued:?}");
    }
}
