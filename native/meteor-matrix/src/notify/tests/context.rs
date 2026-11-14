//! The way around a sync that fails for a push: `/context` and what the server
//! has on the room.

use super::*;
use meteor_sync::PUSH_ROOM_CONNECTION;

fn context_answer(event: Value) -> Route {
    Route::ok(json!({
        "event": event,
        "events_before": [],
        "events_after": [],
        "state": [
            member(BOB, "join", Some("Bob")),
            state_event("m.room.name", "", json!({ "name": "The room" })),
        ],
    }))
}

/// The server as it is when only the sync of the push's room is out of order.
fn sync_broken_with(gone: &Stopped, failure: Route, event: Value, rules: Option<Value>) {
    let mut state = gone.server.state();
    state
        .outages
        .push((PUSH_ROOM_CONNECTION.to_owned(), failure));
    state.rooms_api = Some(Box::new(move |line, _| {
        if line.contains("/context/") {
            Some(context_answer(event.clone()))
        } else if line.contains("/pushrules/") {
            let rules = rules.clone();
            rules.map(|rules| Route::ok(json!({ "global": rules })))
        } else if line.contains("/state/m.room.member/") {
            Some(Route::ok(
                json!({ "membership": "join", "displayname": "Alice" }),
            ))
        } else {
            None
        }
    }));
}

fn out_of_order() -> Route {
    Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_UNRECOGNIZED", "error": "unknown endpoint" }),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failing_sync_leaves_the_push_to_context() {
    let gone = signed_in_and_gone("notify-context").await;
    let event = message(EVENT, BOB, "by way of context");
    sync_broken_with(&gone, out_of_order(), event, None);

    let data = gone.fetch().await;

    assert_eq!(body_of(&data), Some("by way of context"));
    assert_eq!(data.sender_name.as_deref(), Some("Bob"));
    assert_eq!(data.room_name.as_deref(), Some("The room"));
    assert_eq!(gone.server.requests.count("/context/"), 1);
    assert_eq!(gone.account.card().unread.unread_count, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rule_of_the_user_holds_for_what_context_brought() {
    let gone = signed_in_and_gone("notify-context-rules").await;
    let event = message(EVENT, BOB, "muted");
    let rules = json!({
        "override": [{
            "rule_id": "the room",
            "default": false,
            "enabled": true,
            "conditions": [
                { "kind": "event_match", "key": "room_id", "pattern": ROOM },
            ],
            "actions": [],
        }],
        "underride": [{
            "rule_id": ".m.rule.message",
            "default": true,
            "enabled": true,
            "conditions": [
                { "kind": "event_match", "key": "type", "pattern": "m.room.message" },
            ],
            "actions": ["notify"],
        }],
    });
    sync_broken_with(&gone, out_of_order(), event, Some(rules));

    assert_status(&gone.fetch().await, PushNotificationStatus::FilteredOut);
}

#[tokio::test(crate = "crate::testing::scoped", flavor = "multi_thread")]
async fn what_context_brought_is_decrypted_like_anything_else() {
    let (gone, _) = device_up_and_gone("notify-context-key").await;
    let sender = Sender::of(&gone).await;
    sender.share_key().await;
    let event = sender.encrypted("sealed").await;
    sync_broken_with(&gone, out_of_order(), event, None);

    let data = gone.fetch().await;

    assert_eq!(body_of(&data), Some("sealed"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_context_does_not_know_is_not_found() {
    let gone = signed_in_and_gone("notify-context-unknown").await;
    let unknown = Route::with_status(
        "404 Not Found",
        json!({ "errcode": "M_NOT_FOUND", "error": "no such event" }),
    );
    {
        let mut state = gone.server.state();
        let sync = (PUSH_ROOM_CONNECTION.to_owned(), out_of_order());
        state.outages.push(sync);
        state.outages.push(("/context/".to_owned(), unknown));
    }

    assert_status(&gone.fetch().await, PushNotificationStatus::NotFound);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_session_that_is_over_is_not_taken_to_context() {
    let gone = signed_in_and_gone("notify-context-session").await;
    let refusal = Route::with_status(
        "401 Unauthorized",
        json!({ "errcode": "M_UNKNOWN_TOKEN", "error": "gone" }),
    );
    sync_broken_with(&gone, refusal, message(EVENT, BOB, "?"), None);

    assert_status(&gone.fetch().await, PushNotificationStatus::Failed);
    assert_eq!(gone.server.requests.count("/context/"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_is_forbidden_is_not_taken_to_context() {
    let gone = signed_in_and_gone("notify-context-forbidden").await;
    let refusal = Route::with_status(
        "403 Forbidden",
        json!({ "errcode": "M_FORBIDDEN", "error": "no" }),
    );
    sync_broken_with(&gone, refusal, message(EVENT, BOB, "?"), None);

    assert_status(&gone.fetch().await, PushNotificationStatus::Failed);
    assert_eq!(gone.server.requests.count("/context/"), 0);
}
