//! Shortcodes of custom image reactions are looked up without holding up the
//! timeline that shows them.

use crate::client::{
    messages::reaction_shortcodes::{reaction_group_shortcode, subscribe_to_resolved_shortcodes},
    session::lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests},
    testing::homeserver::{OWN_USER_ID, Route, routed_client_with_event_cache_store, text_event},
    testing::slow_event_store::SlowEventLookup,
    timeline::snapshot,
    timeline::{TimelineTarget, clear_room_timelines, ensure_timeline, remove_room_timeline},
};
use matrix_sdk::{
    Client,
    ruma::{MilliSecondsSinceUnixEpoch, RoomId, owned_event_id},
};
use matrix_sdk_base::event_cache::store::IntoEventCacheStore;
use matrix_sdk_ui::timeline::{ReactionInfo, ReactionStatus};
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};

const ROOM: &str = "!shortcodes:localhost";
const TARGET: &str = "$target";
const REACTION: &str = "$reaction";
const KEY: &str = "mxc://localhost/party";
/// Stands in for a slow homeserver.
const LOOKUP_DELAY: Duration = Duration::from_millis(1_500);
const OTHER_ROOM: &str = "!other-shortcodes:localhost";
const FOCUSED: TimelineTarget<'static> = TimelineTarget {
    room_id: ROOM,
    thread_root_event_id: None,
    focused_event_id: Some(TARGET),
};

fn reaction_event() -> Value {
    json!({
        "type": "m.reaction",
        "sender": OWN_USER_ID,
        "event_id": REACTION,
        "origin_server_ts": 20,
        "content": {
            "m.relates_to": { "rel_type": "m.annotation", "event_id": TARGET, "key": KEY },
            "com.beeper.reaction.shortcode": ":party:",
        },
    })
}

fn published_reactions(key: &str) -> Vec<Value> {
    snapshot::current(key)
        .map(|snapshot| {
            snapshot
                .items
                .iter()
                .filter_map(|item| serde_json::from_slice::<Value>(&item.encoded).ok())
                .flat_map(|message| message["reactions"].as_array().cloned().unwrap_or_default())
                .collect()
        })
        .unwrap_or_default()
}

/// A client whose store takes [`LOOKUP_DELAY`] to find [`REACTION`], and
/// whose homeserver answers `/context` around [`TARGET`] after `context_delay`.
async fn slow_lookup_client(context_delay: Duration) -> Client {
    let store = SlowEventLookup::new(|event_id| {
        if event_id.as_str() == REACTION {
            LOOKUP_DELAY
        } else {
            Duration::ZERO
        }
    })
    .into_event_cache_store();
    let (client, _requests) = routed_client_with_event_cache_store(ROOM, store, move |line| {
        line.contains("/context/").then(|| {
            let mut route = Route::ok(json!({
                "event": text_event(TARGET, "Party", 10),
                "events_before": [],
                "events_after": [reaction_event()],
                "state": [],
            }));
            route.delay = context_delay;
            route
        })
    })
    .await;
    client
}

fn remembered_shortcode() -> Option<String> {
    let reaction = ReactionInfo {
        timestamp: MilliSecondsSinceUnixEpoch::now(),
        status: ReactionStatus::RemoteToRemote(owned_event_id!("$reaction")),
    };
    reaction_group_shortcode(KEY, [&reaction])
}

/// A focused timeline's events aren't in the room's loaded events, so the
/// shortcode of its reaction is looked up in the store, which is slow here.
/// Only timelines of the room are told when it is known.
#[tokio::test]
async fn a_slow_shortcode_lookup_does_not_hold_up_the_timeline() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let client = slow_lookup_client(Duration::ZERO).await;
    replace_client_for_tests(Some(Arc::new(client))).await;
    let other_room = match RoomId::parse(OTHER_ROOM) {
        Ok(room_id) => room_id,
        Err(error) => panic!("{error:?}"),
    };
    let other_room_resolved = subscribe_to_resolved_shortcodes(&other_room);

    let opened = tokio::time::timeout(LOOKUP_DELAY / 2, ensure_timeline(FOCUSED)).await;
    let shown_at_once = published_reactions(&FOCUSED.key());
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    let labelled = loop {
        let reactions = published_reactions(&FOCUSED.key());
        if reactions
            .iter()
            .any(|reaction| reaction["shortcode"] == ":party:")
            || tokio::time::Instant::now() >= deadline
        {
            break reactions;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    };
    let other_room_told = other_room_resolved.has_changed();

    remove_room_timeline(ROOM).await;
    replace_client_for_tests(None).await;
    assert!(
        matches!(opened, Ok(Ok(_))),
        "the timeline waited for the lookup"
    );
    assert_eq!(shown_at_once.len(), 1);
    assert_eq!(shown_at_once[0]["key"], KEY);
    assert_eq!(labelled.len(), 1);
    assert_eq!(labelled[0]["shortcode"], ":party:");
    assert!(matches!(other_room_told, Ok(false)), "{other_room_told:?}");
}

/// A timeline whose creation was cancelled, e.g. by signing out, looks up
/// nothing for the next session's cache.
#[tokio::test]
async fn a_cancelled_timeline_remembers_no_shortcode() {
    let _serial = MAIN_SESSION_TESTS.lock().await;
    let context_delay = LOOKUP_DELAY / 3;
    let client = slow_lookup_client(context_delay).await;
    replace_client_for_tests(Some(Arc::new(client))).await;

    let creating = tokio::spawn(ensure_timeline(FOCUSED));
    tokio::time::sleep(context_delay / 2).await;
    clear_room_timelines(&crate::client::session::registry::current()).await;
    let created = creating.await;
    tokio::time::sleep(context_delay + LOOKUP_DELAY * 2).await;
    let remembered = remembered_shortcode();

    remove_room_timeline(ROOM).await;
    replace_client_for_tests(None).await;
    assert!(
        !matches!(created, Ok(Ok(_))),
        "the creation was not cancelled"
    );
    assert_eq!(remembered, None);
}
