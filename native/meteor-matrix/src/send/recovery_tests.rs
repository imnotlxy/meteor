//! What a row does when the server doesn't take it: how it finds its way back
//! without sync, what it holds up while it can't get through, and how a
//! reaction toggled in the meantime ends up.

use super::{
    RoomMessages, SendOutcome, SendUpdate,
    limits::LimitScope,
    send_tests::{
        Chat, ROOM, assert_no_pause, created_before_any_sync, decrypts, encryption, forbidden,
        rate_limited, read_as, room, target, text,
    },
};
use crate::{
    crypto::{
        pause,
        test_server::{ALICE, BOB, RoomEvent},
    },
    runtime::{
        MatrixRuntime,
        testing::{App, SessionEnder, member, state_event},
    },
};
use meteor_net::testing::{HeldAnswers, Route};
use meteor_store::SendStage;
use ruma::OwnedEventId;
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};
use tokio::time::Instant;

const LONGER_THAN_ANY_TEST: u64 = 3_600_000;

pub(super) fn unavailable() -> Route {
    Route::with_status(
        "503 Service Unavailable",
        json!({ "errcode": "M_UNKNOWN", "error": "busy" }),
    )
}

pub(super) fn limited_for(millis: u64) -> Route {
    Route::with_status(
        "429 Too Many Requests",
        json!({ "errcode": "M_LIMIT_EXCEEDED", "error": "slow", "retry_after_ms": millis }),
    )
}

pub(super) async fn until(condition: impl Fn() -> bool) {
    while !condition() {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
}

impl Chat {
    /// Sends and sees it through, however often it has to wait for the server.
    async fn delivered(&self, body: &str) -> OwnedEventId {
        let mut updates = self.session.send.subscribe();
        let txn_id = self.messages.send_text(&target(), text(body), None).await;
        let txn_id = match txn_id {
            Ok(txn_id) => txn_id,
            Err(error) => panic!("{error:?}"),
        };
        loop {
            match self.session.send.outcome(&mut updates, &txn_id).await {
                Ok(SendOutcome::Sent(event_id)) => return event_id,
                Ok(SendOutcome::Waiting) => {}
                other => panic!("{body}: {other:?}"),
            }
        }
    }

    async fn toggle(&self, event_id: &OwnedEventId, key: &str) {
        let room = target();
        let toggled = self.messages.toggle_reaction(&room, event_id, key, None);
        let toggled = toggled.await;
        assert!(toggled.is_ok(), "{toggled:?}");
    }

    pub(in crate::send) async fn restarted(self) -> Self {
        let Self {
            app,
            session,
            messages,
        } = self;
        drop((session, messages));
        let (server, dir) = app.stop().await;
        let ender = SessionEnder::default();
        let runtime = MatrixRuntime::new(ender.callback());
        let app = App::on(server, dir, Arc::new(runtime), ender).await;
        let Some(session) = app.foreground().session() else {
            panic!("the account did not come back");
        };
        let messages = RoomMessages::new(session.clone());
        Self {
            app,
            session,
            messages,
        }
    }

    fn reactions_to(&self, event_id: &OwnedEventId) -> Vec<Value> {
        let events = self.events().into_iter();
        let reactions = events.filter(|event| {
            event.event_type == "m.reaction"
                && event.content["m.relates_to"]["event_id"] == event_id.as_str()
        });
        reactions.map(|event| event.content).collect()
    }

    async fn has_unsent(&self) -> bool {
        let rows = self.session.store.read(|tx| tx.all_sends()).await;
        let rows = rows.unwrap_or_else(|error| panic!("{error}"));
        rows.iter().any(|row| row.stage != SendStage::Sent)
    }

    fn requests_of(&self, fragment: &str) -> usize {
        self.app.server.requests.count(fragment)
    }

    pub(super) fn fail_next(&self, fragment: &'static str, route: Route) {
        self.app.server.state().failures.push((fragment, route));
    }

    fn outage(&self, text: &str, route: Route) {
        let outage = (text.to_owned(), route);
        self.app.server.state().outages.push(outage);
    }

    fn outage_ends(&self) {
        self.app.server.state().outages.clear();
    }

    async fn reacted(&self, event_id: &OwnedEventId, key: &str) {
        // What was sent just before may tell so only now: its outcome can be
        // read from its row ahead of the update.
        let earlier = self.events();
        let is_earlier = |sent: &OwnedEventId| earlier.iter().any(|e| e.event_id == sent.as_str());
        let mut updates = self.session.send.subscribe();
        self.toggle(event_id, key).await;
        loop {
            match updates.recv().await {
                Ok(SendUpdate::Sent { event_id, .. }) if !is_earlier(&event_id) => return,
                Ok(_) => {}
                Err(error) => panic!("{error}"),
            }
        }
    }

    async fn reacted_off(&self, event_id: &OwnedEventId, key: &str) {
        self.reacted(event_id, key).await;
    }

    /// Takes the reaction off, with the redaction stopped at the server.
    async fn removal_in_flight(&self, event_id: &OwnedEventId, key: &str) -> HeldAnswers {
        let held = self.app.server.requests.hold("/redact/");
        self.toggle(event_id, key).await;
        held.until_arrived().await;
        held
    }

    /// The order the server got its redactions and reactions in.
    fn aggregations_in_order(&self) -> Vec<&'static str> {
        let lines = self.app.server.state().requests.clone();
        let kinds = lines.iter().filter_map(|(line, _)| {
            if line.contains("/redact/") {
                Some("redact")
            } else if line.contains("/send/m.reaction") {
                Some("react")
            } else {
                None
            }
        });
        kinds.collect()
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lost_connection_is_recovered_from_with_sync_stopped() {
    let chat = Chat::in_room("send-recovers-stopped", false).await;
    chat.session.sync.stop_syncing().await;
    // All of it, as an answer to what the device still has to set up would
    // end the wait before it comes to looking at the server.
    chat.outage("/", Route::hang_up());
    let probes = chat.requests_of("/versions");
    let connection_returns = async {
        until(|| chat.requests_of("/versions") > probes).await;
        chat.outage_ends();
    };

    tokio::join!(chat.delivered("no sync needed"), connection_returns);

    assert_eq!(chat.events().len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lost_connection_is_recovered_from_during_a_long_poll() {
    let chat = Chat::in_room("send-recovers-polling", false).await;
    let long_poll = chat.app.server.requests.hold("/sync");
    long_poll.until_arrived().await;
    chat.fail_next("/send/m.room.message", Route::hang_up());

    chat.delivered("no waiting for sync").await;

    assert_eq!(chat.events().len(), 1);
    long_poll.release();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_answers_and_still_takes_nothing_is_left_alone_for_longer() {
    let chat = Chat::in_room("send-recovers-backoff", false).await;
    chat.session.sync.stop_syncing().await;
    chat.fail_next("/send/m.room.message", Route::hang_up());
    chat.fail_next("/send/m.room.message", Route::hang_up());
    let started = Instant::now();

    chat.delivered("third time lucky").await;

    assert!(started.elapsed() >= Duration::from_secs(1));
    assert_eq!(chat.requests_of("/send/m.room.message"), 3);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn getting_through_ends_the_backing_off() {
    let chat = Chat::in_room("send-recovers-reset", false).await;
    chat.session.sync.stop_syncing().await;
    chat.fail_next("/send/m.room.message", Route::hang_up());
    chat.fail_next("/send/m.room.message", Route::hang_up());
    chat.delivered("after a while").await;
    chat.fail_next("/send/m.room.message", Route::hang_up());
    let started = Instant::now();

    chat.delivered("right back").await;

    assert!(started.elapsed() < Duration::from_secs(1));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_to_anything_else_ends_the_wait() {
    let chat = Chat::in_room("send-recovers-answer", false).await;
    let first = chat.sent("first").await;
    chat.session.sync.stop_syncing().await;
    let versions = chat.app.server.requests.hold("/versions");
    chat.fail_next("/send/m.room.message", Route::hang_up());

    let answered = async {
        versions.until_arrived().await;
        chat.reacted(&first, "👍").await;
    };
    tokio::join!(chat.delivered("back"), answered);

    versions.release();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn something_new_in_the_queue_looks_at_what_waits() {
    let chat = Chat::in_room("send-recovers-enqueue", false).await;
    chat.session.sync.encryption_set_up_tried().await;
    chat.session.sync.stop_syncing().await;
    let versions = chat.app.server.requests.hold("/versions");
    chat.fail_next("/send/m.room.message", Route::hang_up());

    let queued_meanwhile = async {
        versions.until_arrived().await;
        chat.delivered("second").await;
    };
    tokio::join!(chat.delivered("first"), queued_meanwhile);

    let bodies: Vec<Value> = chat
        .events()
        .iter()
        .map(|e| e.content["body"].clone())
        .collect();
    assert_eq!(bodies, [json!("first"), json!("second")]);
    versions.release();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_got_no_answer_leaves_independent_rows_going() {
    let chat = Chat::in_room("send-waiting-around", false).await;
    let first = chat.sent("first").await;
    let second = chat.sent("second").await;
    chat.session.sync.stop_syncing().await;
    let versions = chat.app.server.requests.hold("/versions");
    chat.outage(first.as_str(), Route::hang_up());

    chat.toggle(&first, "👍").await;
    versions.until_arrived().await;
    chat.reacted(&second, "👍").await;
    until(|| chat.session.send.is_paused(room())).await;

    chat.outage_ends();
    versions.release();
    until(|| !chat.reactions_to(&first).is_empty()).await;
    assert!(!chat.session.send.is_paused(room()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_aggregation_kept_out_by_server_errors_leaves_the_others_going() {
    let chat = Chat::in_room("send-aggregations-5xx", false).await;
    let first = chat.sent("first").await;
    let second = chat.sent("second").await;
    chat.outage(first.as_str(), unavailable());

    chat.toggle(&first, "👍").await;
    until(|| chat.requests_of("/send/m.reaction") > 0).await;
    chat.reacted(&second, "👍").await;
    assert!(chat.reactions_to(&first).is_empty());
    let limits = chat.session.send.gates().limits();
    assert!(limits.closed_until(LimitScope::Events).is_none());

    chat.outage_ends();
    until(|| !chat.reactions_to(&first).is_empty()).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_aggregation_kept_out_by_rate_limits_leaves_the_others_going() {
    let chat = Chat::in_room("send-aggregations-429", false).await;
    let first = chat.sent("first").await;
    let second = chat.sent("second").await;
    chat.outage(first.as_str(), rate_limited());
    let mut updates = chat.session.send.subscribe();

    chat.toggle(&first, "👍").await;
    chat.reacted(&second, "👍").await;
    assert!(chat.reactions_to(&first).is_empty());

    chat.outage_ends();
    until(|| !chat.reactions_to(&first).is_empty()).await;
    assert_no_pause(&mut updates);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_holds_back_what_it_goes_for_and_nothing_else() {
    let chat = Chat::in_room("send-limit-scope", false).await;
    let first = chat.sent("first").await;
    let second = chat.sent("second").await;
    chat.reacted(&second, "👍").await;
    let limits = chat.session.send.gates().limits();
    chat.fail_next("/send/m.reaction", limited_for(LONGER_THAN_ANY_TEST));

    chat.toggle(&first, "👍").await;
    until(|| limits.closed_until(LimitScope::Events).is_some()).await;
    let messages = chat.requests_of("/send/m.room.message");
    let message = chat
        .messages
        .send_text(&target(), text("later"), None)
        .await;
    assert!(message.is_ok(), "{message:?}");
    chat.toggle(&second, "👍").await;
    until(|| chat.requests_of("/redact/") == 1).await;

    assert_eq!(chat.requests_of("/send/m.room.message"), messages);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_a_rate_limit_holds_back_goes_once_it_is_over() {
    let chat = Chat::in_room("send-limit-over", false).await;
    let first = chat.sent("first").await;
    let limits = chat.session.send.gates().limits();
    chat.fail_next("/send/m.reaction", limited_for(500));

    chat.toggle(&first, "👍").await;
    until(|| limits.last_closed_until(LimitScope::Events).is_some()).await;
    let Some(open_again) = limits.last_closed_until(LimitScope::Events) else {
        panic!("the limit went away");
    };
    let messages = chat.requests_of("/send/m.room.message");
    let message = chat
        .messages
        .send_text(&target(), text("later"), None)
        .await;
    assert!(message.is_ok(), "{message:?}");

    until(|| chat.requests_of("/send/m.room.message") > messages).await;
    assert!(Instant::now() >= open_again);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_put_back_goes_out_after_its_removal() {
    let chat = Chat::in_room("send-reaction-again", false).await;
    let event_id = chat.sent("toggle me").await;
    chat.reacted(&event_id, "👍").await;
    let removal = chat.removal_in_flight(&event_id, "👍").await;

    chat.toggle(&event_id, "👍").await;
    chat.sent("everything had its chance").await;
    assert_eq!(chat.requests_of("/send/m.reaction"), 1);
    removal.release();
    until(|| chat.requests_of("/send/m.reaction") == 2).await;

    assert_eq!(chat.aggregations_in_order(), ["react", "redact", "react"]);
    until(|| chat.reactions_to(&event_id).len() == 2).await;
}

/// Whether the toggle finds the removal waiting or being retried decides how
/// the reaction stays, which is the queue's to test. That it does is this one's.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_put_back_while_its_removal_waits_for_the_server_stays() {
    let chat = Chat::in_room("send-reaction-waiting-removal", false).await;
    let event_id = chat.sent("toggle me").await;
    chat.reacted(&event_id, "👍").await;
    chat.outage("/redact/", Route::hang_up());
    chat.toggle(&event_id, "👍").await;
    until(|| chat.requests_of("/redact/") > 0).await;

    chat.toggle(&event_id, "👍").await;
    let mut updates = chat.session.send.subscribe();
    chat.outage_ends();
    while chat.has_unsent().await {
        assert!(updates.recv().await.is_ok());
    }

    let events = chat.events();
    let removed = events
        .iter()
        .filter(|event| event.event_type == "m.room.redaction");
    let left_standing = chat.reactions_to(&event_id).len() - removed.count();
    assert_eq!(left_standing, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_is_put_back_after_a_removal_no_sync_reported_yet() {
    let chat = Chat::in_room("send-reaction-removed", false).await;
    let event_id = chat.sent("toggle me").await;
    chat.reacted(&event_id, "👍").await;
    chat.reacted_off(&event_id, "👍").await;

    chat.reacted(&event_id, "👍").await;

    assert_eq!(chat.aggregations_in_order(), ["react", "redact", "react"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn toggling_on_and_off_behind_a_removal_ends_with_the_removal() {
    let chat = Chat::in_room("send-reaction-off-again", false).await;
    let event_id = chat.sent("toggle me").await;
    chat.reacted(&event_id, "👍").await;
    let removal = chat.removal_in_flight(&event_id, "👍").await;

    chat.toggle(&event_id, "👍").await;
    chat.toggle(&event_id, "👍").await;
    removal.release();
    chat.sent("after everything").await;

    assert_eq!(chat.aggregations_in_order(), ["react", "redact"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn toggling_three_times_behind_a_removal_puts_it_back_once() {
    let chat = Chat::in_room("send-reaction-thrice", false).await;
    let event_id = chat.sent("toggle me").await;
    chat.reacted(&event_id, "👍").await;
    let removal = chat.removal_in_flight(&event_id, "👍").await;

    for _ in 0..3 {
        chat.toggle(&event_id, "👍").await;
    }
    removal.release();
    until(|| chat.requests_of("/send/m.reaction") == 2).await;
    chat.sent("after everything").await;

    assert_eq!(chat.aggregations_in_order(), ["react", "redact", "react"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_removal_the_server_refuses_leaves_the_reaction_as_wanted() {
    let chat = Chat::in_room("send-reaction-refused", false).await;
    let event_id = chat.sent("toggle me").await;
    chat.reacted(&event_id, "👍").await;
    let held = chat.app.server.requests.hold("/redact/");
    chat.fail_next("/redact/", forbidden());
    chat.toggle(&event_id, "👍").await;
    held.until_arrived().await;

    chat.toggle(&event_id, "👍").await;
    held.release();
    chat.sent("after everything").await;

    assert_eq!(chat.aggregations_in_order(), ["react", "redact"]);
    chat.toggle(&event_id, "👍").await;
    until(|| chat.requests_of("/redact/") == 2).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_being_sent_can_go_off_and_on_again() {
    let chat = Chat::in_room("send-reaction-in-flight", false).await;
    let event_id = chat.sent("toggle me").await;
    let reaction = chat.app.server.requests.hold("/send/m.reaction");

    chat.toggle(&event_id, "👍").await;
    reaction.until_arrived().await;
    chat.toggle(&event_id, "👍").await;
    chat.toggle(&event_id, "👍").await;
    let removal = chat.app.server.requests.hold("/redact/");
    reaction.release();
    removal.until_arrived().await;
    chat.sent("everything had its chance").await;
    assert_eq!(chat.requests_of("/send/m.reaction"), 1);
    removal.release();
    until(|| chat.requests_of("/send/m.reaction") == 2).await;

    assert_eq!(chat.aggregations_in_order(), ["react", "redact", "react"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_behind_its_removal_survives_a_restart() {
    let chat = Chat::in_room("send-reaction-restart", false).await;
    let event_id = chat.sent("toggle me").await;
    chat.reacted(&event_id, "👍").await;
    let removal = chat.removal_in_flight(&event_id, "👍").await;
    chat.toggle(&event_id, "👍").await;

    let chat = chat.restarted().await;
    removal.release();
    until(|| chat.requests_of("/send/m.reaction") == 2).await;

    let order = chat.aggregations_in_order();
    assert_eq!(order.last(), Some(&"react"));
    assert_eq!(order.iter().filter(|kind| **kind == "react").count(), 2);
}

/// `history_visibility` isn't known before the first sync, and taking it for
/// the default would hand the key to someone the room keeps out until they join.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invited_member_of_a_joined_only_room_gets_no_key_before_the_first_sync() {
    let chat = Chat::signed_in("send-joined-only").await;
    let bob = chat.bob().await;
    let members = vec![member(ALICE, "join", None), member(BOB, "invite", None)];
    chat.server_members(members);
    created_before_any_sync(&chat).await;
    let visibility = (
        ROOM.to_owned(),
        "m.room.history_visibility".to_owned(),
        String::new(),
    );
    let joined_only = json!({ "history_visibility": "joined" });
    chat.app
        .server
        .state()
        .room_state
        .insert(visibility, joined_only.clone());

    let first = chat.sent("before joining").await;

    assert_eq!(chat.events()[0].event_type, "m.room.encrypted");
    assert!(!decrypts(&bob, &chat.event(&first)).await);

    let mut joined = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    chat.server_members(joined.clone());
    joined.push(state_event("m.room.encryption", "", encryption()));
    joined.push(state_event("m.room.history_visibility", "", joined_only));
    chat.app
        .sync_rooms(json!({ ROOM: { "initial": true, "required_state": joined, "timeline": [] } }))
        .await;
    let second = chat.sent("after joining").await;

    let read = read_as(&bob, &chat.event(&second)).await;
    assert_eq!(read["content"]["body"], "after joining");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_limited_key_share_is_waited_out_and_reaches_everyone() {
    let chat = Chat::in_room("send-key-limited", true).await;
    let bob = chat.bob().await;
    chat.fail_next("/sendToDevice/", rate_limited());
    let mut updates = chat.session.send.subscribe();

    let event_id = chat.sent("keyed").await;

    let read = read_as(&bob, &chat.event(&event_id)).await;
    assert_eq!(read["content"]["body"], "keyed");
    assert_no_pause(&mut updates);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_taken_back_while_it_waits_out_a_rate_limit_is_redacted_once_it_goes() {
    let chat = Chat::in_room("send-limit-taken-back", false).await;
    let waiting = pause::arm("send.limit.closed");
    chat.fail_next("/send/m.room.message", rate_limited());
    let mut updates = chat.session.send.subscribe();
    let txn_id = chat
        .messages
        .send_text(&target(), text("never mind"), None)
        .await;
    let Ok(txn_id) = txn_id else {
        panic!("{txn_id:?}");
    };
    waiting.until_arrived().await;

    let discarded = chat.messages.discard(&txn_id).await;
    waiting.release();
    while chat.has_unsent().await {
        assert!(updates.recv().await.is_ok());
    }

    assert!(discarded.is_ok(), "{discarded:?}");
    let events = chat.events();
    let [message, redaction] = events.as_slice() else {
        panic!("{events:?}");
    };
    assert_eq!(message.content["body"], "never mind");
    assert_eq!(redaction.event_type, "m.room.redaction");
    assert_eq!(redaction.content["redacts"], message.event_id.as_str());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_put_back_while_its_removal_waits_out_a_rate_limit_goes_out_after_it() {
    let chat = Chat::in_room("send-limit-removal-put-back", false).await;
    let event_id = chat.sent("toggle me").await;
    chat.reacted(&event_id, "👍").await;
    let waiting = pause::arm("send.limit.closed");
    chat.fail_next("/redact/", rate_limited());
    chat.toggle(&event_id, "👍").await;
    waiting.until_arrived().await;

    chat.toggle(&event_id, "👍").await;
    let mut updates = chat.session.send.subscribe();
    waiting.release();
    while chat.has_unsent().await {
        assert!(updates.recv().await.is_ok());
    }

    assert_eq!(chat.requests_of("/send/m.reaction"), 2);
    let order = chat.aggregations_in_order();
    assert_eq!(order, ["react", "redact", "redact", "react"]);
    until(|| chat.reactions_to(&event_id).len() == 2).await;
    let events = chat.events();
    let redactions: Vec<&RoomEvent> = events
        .iter()
        .filter(|event| event.event_type == "m.room.redaction")
        .collect();
    let first_reaction = events.iter().find(|event| event.event_type == "m.reaction");
    let Some(first_reaction) = first_reaction else {
        panic!("{events:?}");
    };
    let [redaction] = redactions.as_slice() else {
        panic!("{redactions:?}");
    };
    assert_eq!(
        redaction.content["redacts"],
        first_reaction.event_id.as_str()
    );
}
