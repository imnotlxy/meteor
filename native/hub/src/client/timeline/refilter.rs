//! Rebuilding open timelines whose event filter no longer matches the
//! "Hide unknown events" setting.

use super::{
    FOCUS_KEY_SEPARATOR, RoomTimelineState, THREAD_KEY_SEPARATOR,
    reconnect::{OwnedTarget, rebuild_timeline},
    registry::{ROOM_TIMELINES, RoomTimelineEntry},
};
use crate::client::{session::lifecycle::current_client, timeline::unknown_msgtypes};
use futures_util::future::join_all;
use std::sync::Arc;

/// Rebuilds every open timeline, retained ones included, that was built with
/// the other setting, and returns once all of them are in place, so room
/// previews read afterwards come from the rebuilt ones. Each carries over
/// what it showed, like a timeline rebuilt after a reconnect, so Dart keeps
/// its scroll position.
pub(in crate::client) async fn refilter_open_timelines() {
    let keys = ROOM_TIMELINES
        .current()
        .read()
        .await
        .keys()
        .cloned()
        .collect::<Vec<_>>();
    join_all(keys.into_iter().map(refilter_timeline)).await;
}

async fn refilter_timeline(key: String) {
    let Some(stale) = settled_timeline_under(&key).await else {
        return;
    };
    if stale.handled_events.hides_unknown_msgtypes() == unknown_msgtypes::are_hidden() {
        return;
    }
    let shown = stale.messages.read().await.to_vec();
    rebuild_timeline(target_of_key(&key), stale.timeline.clone(), shown).await;
}

/// The ready timeline under `key`, once a creation in progress there has
/// settled: one that began before the setting changed may still have taken
/// the old one.
async fn settled_timeline_under(key: &str) -> Option<Arc<RoomTimelineState>> {
    let client = current_client().await.ok()?;
    loop {
        let creation = match ROOM_TIMELINES.current().read().await.get(key) {
            Some(RoomTimelineEntry::Ready(timeline)) => return Some(timeline.clone()),
            Some(RoomTimelineEntry::Creating(creation))
                if Arc::ptr_eq(&creation.client, &client) =>
            {
                creation.timeline.clone()
            }
            _ => return None,
        };
        let _ = creation.await;
    }
}

/// Reverses [`super::TimelineTarget::key`].
fn target_of_key(key: &str) -> OwnedTarget {
    let (rest, focused_event_id) = match key.split_once(FOCUS_KEY_SEPARATOR) {
        Some((rest, event_id)) => (rest, Some(event_id.to_owned())),
        None => (key, None),
    };
    let (room_id, thread_root_event_id) = match rest.split_once(THREAD_KEY_SEPARATOR) {
        Some((room_id, root)) => (room_id, Some(root.to_owned())),
        None => (rest, None),
    };
    OwnedTarget {
        room_id: room_id.to_owned(),
        thread_root_event_id,
        focused_event_id,
    }
}

#[cfg(test)]
mod tests {
    use super::{refilter_timeline, target_of_key};
    use crate::client::{
        session::lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests},
        testing::homeserver::{OWN_USER_ID, ROOM_ID, synced_client, text_event},
        timeline::unknown_msgtypes::set_hidden_for_tests,
        timeline::{TimelineTarget, ensure_timeline, remove_room_timeline},
    };
    use serde_json::json;
    use std::{collections::HashMap, sync::Arc};

    /// Event id to message id, of what the open timeline under [`ROOM_ID`]
    /// shows.
    async fn shown_messages() -> Vec<(String, String)> {
        let room_timeline = match ensure_timeline(TimelineTarget::room(ROOM_ID)).await {
            Ok(room_timeline) => room_timeline,
            Err(error) => panic!("opening the timeline failed: {error:?}"),
        };
        room_timeline.flush_projection().await;
        room_timeline
            .messages
            .read()
            .await
            .iter()
            .filter_map(|message| Some((message.event_id.clone()?, message.id.clone())))
            .collect()
    }

    #[tokio::test]
    async fn an_open_timeline_follows_the_setting_and_keeps_its_message_ids() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let weather = json!({
            "type": "m.room.message",
            "sender": OWN_USER_ID,
            "event_id": "$weather",
            "origin_server_ts": 2,
            "content": { "msgtype": "org.example.weather", "body": "Sunny" },
        });
        let client = synced_client(
            vec![
                text_event("$before", "Before", 1),
                weather,
                text_event("$after", "After", 3),
            ],
            || json!({ "chunk": [], "start": "p0" }),
        )
        .await;
        replace_client_for_tests(Some(Arc::new(client))).await;
        set_hidden_for_tests(false);

        let shown = shown_messages().await;
        set_hidden_for_tests(true);
        refilter_timeline(ROOM_ID.to_owned()).await;
        let hidden = shown_messages().await;
        set_hidden_for_tests(false);
        refilter_timeline(ROOM_ID.to_owned()).await;
        let shown_again = shown_messages().await;

        remove_room_timeline(ROOM_ID).await;
        replace_client_for_tests(None).await;
        let event_ids = |messages: &[(String, String)]| {
            messages
                .iter()
                .map(|(event_id, _)| event_id.clone())
                .collect::<Vec<_>>()
        };
        assert_eq!(event_ids(&shown), ["$before", "$weather", "$after"]);
        assert_eq!(event_ids(&hidden), ["$before", "$after"]);
        assert_eq!(event_ids(&shown_again), ["$before", "$weather", "$after"]);
        // Dart keeps the layout and scroll position of the messages it
        // already shows only if they keep their ids.
        let ids = shown.iter().cloned().collect::<HashMap<_, _>>();
        for (event_id, id) in hidden.iter().chain(&shown_again) {
            if let Some(original) = ids.get(event_id)
                && event_id != "$weather"
            {
                assert_eq!(id, original, "{event_id}");
            }
        }
    }

    #[test]
    fn keys_turn_back_into_their_targets() {
        let targets = [
            TimelineTarget::room("!room:localhost"),
            TimelineTarget::thread("!room:localhost", "$root"),
            TimelineTarget {
                room_id: "!room:localhost",
                thread_root_event_id: None,
                focused_event_id: Some("$event"),
            },
            TimelineTarget {
                room_id: "!room:localhost",
                thread_root_event_id: Some("$root"),
                focused_event_id: Some("$event"),
            },
        ];
        for target in targets {
            let owned = target_of_key(&target.key());
            assert_eq!(owned.room_id, target.room_id);
            assert_eq!(
                owned.thread_root_event_id.as_deref(),
                target.thread_root_event_id
            );
            assert_eq!(owned.focused_event_id.as_deref(), target.focused_event_id);
        }
    }
}
