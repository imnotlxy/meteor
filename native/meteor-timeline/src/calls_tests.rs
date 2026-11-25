use crate::{
    calls::{CallOutcome, calls_of, room_calls_of},
    event::Encryption,
    item::{ItemContent, ItemId},
    testing::{
        ALICE, BOB, ME, Room, encrypted, event, for_each_permutation, item_id, power_levels_of,
        redaction, stored_as, text, user,
    },
};
use meteor_dto::{CallIntentData, ChatCallOutcomeData, MessageContent, MessagePreviewData};
use serde_json::{Value, json};

const MEMBER: &str = "org.matrix.msc4143.rtc.member";
const STATE_MEMBER: &str = "org.matrix.msc3401.call.member";
const NOTIFICATION: &str = "org.matrix.msc4075.rtc.notification";
const DECLINE: &str = "org.matrix.msc4310.rtc.decline";
const HOUR: u64 = 3_600_000;

fn join(id: &str, sender: &str, ts: u64, device: &str) -> Value {
    let mut event = event(
        MEMBER,
        id,
        sender,
        ts,
        json!({
            "application": { "type": "m.call", "m.call.intent": "video" },
            "slot_id": "m.call#ROOM",
            "member": { "id": device, "device_id": device, "user_id": sender, "membership": "join" },
            "msc4354_sticky_key": device,
            "transports": { "published": [{ "type": "livekit", "url": "ws://sfu.localhost" }] },
        }),
    );
    event["msc4354_sticky"] = json!({ "duration_ms": HOUR });
    event
}

fn leave(id: &str, sender: &str, ts: u64, device: &str) -> Value {
    event(
        MEMBER,
        id,
        sender,
        ts,
        json!({
            "slot_id": "m.call#ROOM",
            "member": { "id": device, "membership": "leave" },
            "msc4354_sticky_key": device,
            "leave_reason": { "code": "leave" },
        }),
    )
}

fn state_key(sender: &str, device: &str) -> String {
    format!("_{sender}_{device}_m.call")
}

fn state_join(id: &str, sender: &str, ts: u64, device: &str, expires: u64) -> Value {
    let mut event = event(
        STATE_MEMBER,
        id,
        sender,
        ts,
        json!({
            "application": "m.call",
            "call_id": "",
            "scope": "m.room",
            "device_id": device,
            "expires": expires,
            "created_ts": ts,
            "m.call.intent": "audio",
            "foci_preferred": [{ "type": "livekit", "livekit_service_url": "http://jwt.localhost" }],
        }),
    );
    event["state_key"] = json!(state_key(sender, device));
    event
}

fn state_leave(id: &str, sender: &str, ts: u64, device: &str) -> Value {
    let mut event = event(STATE_MEMBER, id, sender, ts, json!({}));
    event["state_key"] = json!(state_key(sender, device));
    event
}

fn notification(id: &str, sender: &str, ts: u64, membership: &str, mentions: Value) -> Value {
    event(
        NOTIFICATION,
        id,
        sender,
        ts,
        json!({
            "slot_id": "m.call#ROOM",
            "msc4354_sticky_key": "m.call#ROOM",
            "notification_type": "ring",
            "m.mentions": mentions,
            "m.relates_to": { "rel_type": "m.reference", "event_id": membership },
            "sender_ts": ts,
            "lifetime": 90_000,
            "m.call.intent": "video",
        }),
    )
}

fn ring(id: &str, sender: &str, ts: u64, membership: &str, user: &str) -> Value {
    notification(
        id,
        sender,
        ts,
        membership,
        json!({ "user_ids": [user], "room": false }),
    )
}

fn decline(id: &str, sender: &str, ts: u64, notification: &str) -> Value {
    event(
        DECLINE,
        id,
        sender,
        ts,
        json!({
            "m.relates_to": { "rel_type": "m.reference", "event_id": notification },
            "msc4354_sticky_key": notification,
        }),
    )
}

/// The ids of the items that show, sorted.
fn shown(room: &Room) -> Vec<String> {
    let mut shown: Vec<String> = room
        .aggregator
        .item_ids()
        .filter(|id| room.item(id).is_some())
        .map(|id| match id {
            ItemId::Event(event_id) => event_id.to_string(),
            ItemId::Local(transaction_id) => transaction_id.to_string(),
        })
        .collect();
    shown.sort();
    shown
}

fn outcome(room: &Room, id: &str) -> CallOutcome {
    match room.item(&item_id(id)).map(|item| item.content) {
        Some(ItemContent::Call(call)) => call.outcome,
        other => panic!("{id} is no call: {other:?}"),
    }
}

/// Alice calls me, rings me, and hangs up after a while; `between` happens
/// while she is in the call.
fn alices_call(between: &[Value]) -> Room {
    let mut room = Room::new();
    room.apply(&join("$alice_in", ALICE, 1_000, "ALICE"));
    room.apply(&ring("$ring", ALICE, 1_100, "$alice_in", ME));
    for event in between {
        room.apply(event);
    }
    room.apply(&leave("$alice_out", ALICE, 60_000, "ALICE"));
    room
}

#[test]
fn a_call_shows_once_at_its_first_event() {
    let room = alices_call(&[
        join("$me_in", ME, 5_000, "MINE"),
        leave("$me_out", ME, 50_000, "MINE"),
    ]);

    assert_eq!(shown(&room), ["$alice_in"]);
    let message = room.message("$alice_in");
    assert!(message.content.is_system());
    assert_eq!(message.preview, MessagePreviewData::Call { is_video: true });
    let MessageContent::Call { call } = message.content else {
        panic!("no call");
    };
    assert_eq!(call.outcome, ChatCallOutcomeData::Ended);
    assert_eq!(call.intent, Some(CallIntentData::Video));
    assert!(!call.is_outgoing);
    assert!(!call.is_open);
    assert_eq!(call.started_at_millis, 1_000);
    assert_eq!(call.ended_at_millis, Some(60_000));
    let participants: Vec<_> = call
        .participants
        .iter()
        .map(|p| p.user_id.as_str())
        .collect();
    assert_eq!(participants, [ALICE, ME]);
}

#[test]
fn a_call_that_rang_for_the_user_who_never_joined_is_missed() {
    let room = alices_call(&[]);

    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Missed);
}

#[test]
fn a_call_answered_on_another_device_is_not_missed() {
    let room = alices_call(&[
        join("$me_in", ME, 5_000, "OTHER"),
        leave("$me_out", ME, 6_000, "OTHER"),
    ]);

    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Ended);
}

#[test]
fn a_call_the_user_declined_is_declined_rather_than_missed() {
    let room = alices_call(&[decline("$no", ME, 2_000, "$ring")]);

    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::DeclinedByUser);
    assert_eq!(shown(&room), ["$alice_in"]);
}

#[test]
fn a_call_others_declined_tells_who() {
    let room = Room::with(&[
        join("$me_in", ME, 1_000, "MINE"),
        ring("$ring", ME, 1_100, "$me_in", ALICE),
        decline("$no", ALICE, 3_000, "$ring"),
        leave("$me_out", ME, 4_000, "MINE"),
    ]);

    assert_eq!(outcome(&room, "$me_in"), CallOutcome::DeclinedByOthers);
    let MessageContent::Call { call } = room.message("$me_in").content else {
        panic!("no call");
    };
    assert!(call.is_outgoing);
    let decliners: Vec<_> = call.decliners.iter().map(|p| p.user_id.as_str()).collect();
    assert_eq!(decliners, [ALICE]);
}

#[test]
fn a_call_nobody_answered_or_declined_went_unanswered() {
    let room = Room::with(&[
        join("$me_in", ME, 1_000, "MINE"),
        ring("$ring", ME, 1_100, "$me_in", ALICE),
        leave("$me_out", ME, 90_000, "MINE"),
    ]);

    assert_eq!(outcome(&room, "$me_in"), CallOutcome::NoAnswer);
}

#[test]
fn a_mention_of_the_room_rings_only_from_whoever_may_notify_it() {
    let room_ring = |room: &mut Room| {
        room.apply(&join("$alice_in", ALICE, 1_000, "ALICE"));
        room.apply(&notification(
            "$ring",
            ALICE,
            1_100,
            "$alice_in",
            json!({ "user_ids": [], "room": true }),
        ));
        room.apply(&leave("$alice_out", ALICE, 60_000, "ALICE"));
    };
    let mut room = Room::new();
    room_ring(&mut room);
    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Ended);

    let mut room = Room::new();
    room.power_levels = Some(power_levels_of(json!({ "users": { ALICE: 100 } })));
    room_ring(&mut room);
    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Missed);
}

#[test]
fn a_notification_that_only_tells_of_a_call_is_not_missed() {
    let mut quiet = ring("$ring", ALICE, 1_100, "$alice_in", ME);
    quiet["content"]["notification_type"] = json!("notification");
    let room = Room::with(&[
        join("$alice_in", ALICE, 1_000, "ALICE"),
        quiet,
        leave("$alice_out", ALICE, 60_000, "ALICE"),
    ]);

    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Ended);
}

#[test]
fn calls_one_after_another_are_items_of_their_own() {
    let room = Room::with(&[
        join("$a_in", ALICE, 1_000, "ALICE"),
        join("$b_in", BOB, 2_000, "BOB"),
        leave("$a_out", ALICE, 3_000, "ALICE"),
        // Alice comes back while Bob is still there: the same call.
        join("$a_back", ALICE, 4_000, "ALICE"),
        leave("$b_out", BOB, 5_000, "BOB"),
        leave("$a_out_again", ALICE, 6_000, "ALICE"),
        text("$chat", BOB, 7_000, "again?"),
        join("$b_again", BOB, 8_000, "BOB"),
        ring("$ring", BOB, 8_100, "$b_again", ME),
        ring("$ring_alice", BOB, 8_200, "$b_again", ALICE),
        leave("$b_done", BOB, 9_000, "BOB"),
    ]);

    assert_eq!(shown(&room), ["$a_in", "$b_again", "$chat"]);
    let MessageContent::Call { call: first } = room.message("$a_in").content else {
        panic!("no call");
    };
    assert_eq!(first.ended_at_millis, Some(6_000));
    assert_eq!(first.participants.len(), 2);
    assert_eq!(outcome(&room, "$a_in"), CallOutcome::Ended);
    assert_eq!(outcome(&room, "$b_again"), CallOutcome::Missed);
}

#[test]
fn state_memberships_make_calls_like_sticky_ones() {
    let room = Room::with(&[
        state_join("$a_in", ALICE, 1_000, "ALICE", HOUR),
        ring("$ring", ALICE, 1_100, "$a_in", ME),
        state_join("$me_in", ME, 2_000, "MINE", HOUR),
        state_leave("$me_out", ME, 3_000, "MINE"),
        state_leave("$a_out", ALICE, 4_000, "ALICE"),
    ]);

    assert_eq!(shown(&room), ["$a_in"]);
    let MessageContent::Call { call } = room.message("$a_in").content else {
        panic!("no call");
    };
    assert_eq!(call.intent, Some(CallIntentData::Audio));
    assert_eq!(call.ended_at_millis, Some(4_000));
    assert_eq!(call.outcome, ChatCallOutcomeData::Ended);
}

#[test]
fn a_membership_that_ran_out_ends_its_call_without_an_end_time() {
    let room = Room::with(&[
        state_join("$a_in", ALICE, 1_000, "ALICE", 10_000),
        state_join("$b_in", BOB, 20_000, "BOB", HOUR),
    ]);

    assert_eq!(shown(&room), ["$a_in", "$b_in"]);
    let (MessageContent::Call { call: first }, MessageContent::Call { call: second }) =
        (room.message("$a_in").content, room.message("$b_in").content)
    else {
        panic!("no calls");
    };
    assert_eq!(first.ended_at_millis, None);
    assert!(!first.is_open);
    assert!(second.is_open);
}

#[test]
fn a_renewed_membership_keeps_its_member_in_the_call() {
    let room = Room::with(&[
        join("$a_in", ALICE, 1_000, "ALICE"),
        join("$a_renewed", ALICE, 1_000 + HOUR - 1, "ALICE"),
        join("$b_in", BOB, 1_000 + HOUR + 10, "BOB"),
    ]);

    assert_eq!(shown(&room), ["$a_in"]);
}

#[test]
fn an_open_call_stays_open_until_its_last_member_leaves() {
    let mut room = Room::with(&[join("$a_in", ALICE, 1_000, "ALICE")]);
    let open = |room: &Room| {
        room.message("$a_in")
            .content
            .call()
            .is_some_and(|call| call.is_open)
    };
    assert!(open(&room));

    room.apply(&text("$chat", BOB, 2_000, "hi"));
    assert!(open(&room));

    let dirty = room.apply(&leave("$a_out", ALICE, 3_000, "ALICE"));
    assert!(dirty.contains(&item_id("$a_in")));
    assert!(!open(&room));
}

#[test]
fn a_call_reads_the_same_whatever_order_its_events_came_in() {
    let events = [
        join("$a_in", ALICE, 1_000, "ALICE"),
        ring("$ring", ALICE, 1_100, "$a_in", ME),
        join("$b_in", BOB, 1_500, "BOB"),
        decline("$no", ME, 2_000, "$ring"),
        leave("$a_out", ALICE, 3_000, "ALICE"),
        leave("$b_out", BOB, 4_000, "BOB"),
    ];
    let expected = Room::with(&events).rendered();
    assert_eq!(expected.len(), 1);
    for_each_permutation(events.len(), |order| {
        let mut room = Room::new();
        for index in order {
            room.apply(&events[*index]);
        }
        assert_eq!(room.rendered(), expected, "in the order {order:?}");
    });
}

#[test]
fn history_that_brings_the_start_of_a_call_moves_it_there() {
    let mut room = Room::with(&[
        ring("$ring", ALICE, 1_100, "$a_in", ME),
        leave("$a_out", ALICE, 60_000, "ALICE"),
    ]);
    assert_eq!(shown(&room), ["$ring"]);
    assert_eq!(outcome(&room, "$ring"), CallOutcome::Missed);

    let dirty = room.apply(&join("$a_in", ALICE, 1_000, "ALICE"));

    assert!(dirty.contains(&item_id("$ring")));
    assert!(dirty.contains(&item_id("$a_in")));
    assert_eq!(shown(&room), ["$a_in"]);
    let MessageContent::Call { call } = room.message("$a_in").content else {
        panic!("no call");
    };
    assert_eq!(call.started_at_millis, 1_000);
    assert_eq!(call.ended_at_millis, Some(60_000));
    assert_eq!(call.outcome, ChatCallOutcomeData::Missed);
}

#[test]
fn a_leave_without_its_call_shows_nothing() {
    let room = Room::with(&[
        leave("$a_out", ALICE, 60_000, "ALICE"),
        state_leave("$b_out", BOB, 61_000, "BOB"),
    ]);

    assert!(shown(&room).is_empty());
}

#[test]
fn a_membership_joins_its_call_once_it_is_decrypted() {
    let mut room = Room::with(&[
        join("$a_in", ALICE, 1_000, "ALICE"),
        encrypted("$me_in", ME, 2_000, None),
        leave("$a_out", ALICE, 60_000, "ALICE"),
    ]);
    assert_eq!(shown(&room), ["$a_in", "$me_in"]);
    let ended_at = |room: &Room| {
        room.message("$a_in")
            .content
            .call()
            .and_then(|call| call.ended_at_millis)
    };
    assert_eq!(ended_at(&room), Some(60_000));

    room.apply_stored(stored_as(
        &join("$me_in", ME, 2_000, "MINE"),
        Encryption::Decrypted,
    ));

    assert_eq!(shown(&room), ["$a_in"]);
    assert_eq!(ended_at(&room), None);
    let MessageContent::Call { call } = room.message("$a_in").content else {
        panic!("no call");
    };
    assert_eq!(call.participants.len(), 2);
    assert!(call.is_open);
}

#[test]
fn a_redacted_notification_no_longer_makes_a_call_missed() {
    let mut room = alices_call(&[]);
    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Missed);

    room.apply(&redaction("$gone", ALICE, 70_000, "$ring"));

    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Ended);
    assert_eq!(shown(&room), ["$alice_in"]);
}

#[test]
fn a_notification_before_any_membership_starts_the_call() {
    let room = Room::with(&[
        ring("$ring", ALICE, 1_000, "$unknown", ME),
        join("$a_in", ALICE, 1_500, "ALICE"),
        leave("$a_out", ALICE, 30_000, "ALICE"),
    ]);

    assert_eq!(shown(&room), ["$ring"]);
    let MessageContent::Call { call } = room.message("$ring").content else {
        panic!("no call");
    };
    assert_eq!(call.started_at_millis, 1_000);
    assert_eq!(call.ended_at_millis, Some(30_000));
    assert_eq!(call.participants.len(), 1);
}

#[test]
fn the_users_own_ring_is_never_missed() {
    let mut room = Room::new();
    room.power_levels = Some(power_levels_of(json!({ "users": { ME: 100 } })));
    room.apply(&notification(
        "$ring",
        ME,
        1_000,
        "$my_membership_never_came",
        json!({ "user_ids": [ME], "room": true }),
    ));

    assert_eq!(outcome(&room, "$ring"), CallOutcome::Ended);
}

fn renewal(id: &str, sender: &str, ts: u64, device: &str, created: u64, expires: u64) -> Value {
    let mut event = state_join(id, sender, ts, device, expires);
    event["content"]["created_ts"] = json!(created);
    event
}

/// `sender` clears the state membership of `owner`'s device.
fn cleared(id: &str, sender: &str, ts: u64, owner: &str, device: &str) -> Value {
    let mut event = event(STATE_MEMBER, id, sender, ts, json!({}));
    event["state_key"] = json!(state_key(owner, device));
    event
}

#[test]
fn a_notification_that_doesnt_say_how_rings_only_in_a_direct_chat() {
    let mut untyped = ring("$ring", ALICE, 1_100, "$alice_in", ME);
    untyped["content"]
        .as_object_mut()
        .map(|content| content.remove("notification_type"));
    let mut room = alices_call(std::slice::from_ref(&untyped));
    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Ended);

    room.is_direct = true;

    assert_eq!(outcome(&room, "$alice_in"), CallOutcome::Missed);
}

#[test]
fn a_decline_counts_whenever_it_was_sent() {
    for (decline_id, at) in [("$no", 1_050), ("$a_no", 1_100)] {
        let room = alices_call(&[decline(decline_id, ME, at, "$ring")]);

        assert_eq!(
            outcome(&room, "$alice_in"),
            CallOutcome::DeclinedByUser,
            "a decline at {at}",
        );
    }
}

#[test]
fn a_membership_someone_else_cleared_ends_it() {
    let room = Room::with(&[
        state_join("$a_in", ALICE, 1_000, "ALICE", HOUR),
        cleared("$a_kicked", BOB, 3_000, ALICE, "ALICE"),
        state_join("$b_in", BOB, 5_000, "BOB", HOUR),
        state_leave("$b_out", BOB, 6_000, "BOB"),
    ]);

    assert_eq!(shown(&room), ["$a_in", "$b_in"]);
    let MessageContent::Call { call } = room.message("$a_in").content else {
        panic!("no call");
    };
    assert_eq!(call.ended_at_millis, Some(3_000));
}

#[test]
fn a_membership_renewed_after_it_ran_out_is_still_in_its_call() {
    let room = Room::with(&[
        state_join("$a_in", ALICE, 1_000, "ALICE", 10_000),
        renewal("$a_renewed", ALICE, 15_000, "ALICE", 1_000, 30_000),
        state_leave("$a_out", ALICE, 20_000, "ALICE"),
    ]);

    assert_eq!(shown(&room), ["$a_in"]);
    let MessageContent::Call { call } = room.message("$a_in").content else {
        panic!("no call");
    };
    assert_eq!(call.ended_at_millis, Some(20_000));
}

#[test]
fn a_membership_that_ran_out_and_joined_anew_starts_another_call() {
    let room = Room::with(&[
        state_join("$a_in", ALICE, 1_000, "ALICE", 10_000),
        state_join("$a_again", ALICE, 15_000, "ALICE", 30_000),
    ]);

    assert_eq!(shown(&room), ["$a_again", "$a_in"]);
}

/// Calls kept up as their events come in any order read as when they came
/// in the order they were sent.
#[test]
fn calls_kept_up_read_as_calls_taken_at_once() {
    let events = [
        state_join("$a_in", ALICE, 1_000, "ALICE", 10_000),
        ring("$ring", ALICE, 1_100, "$a_in", ME),
        decline("$no", ME, 1_050, "$ring"),
        renewal("$a_renewed", ALICE, 15_000, "ALICE", 1_000, 30_000),
        state_leave("$a_out", ALICE, 20_000, "ALICE"),
        join("$b_in", BOB, 25_000, "BOB"),
        ring("$late_ring", ALICE, 26_000, "$a_renewed", ME),
    ];
    let mut sorted = events.clone();
    sorted.sort_by_key(|event| event["origin_server_ts"].as_u64());
    let expected = Room::with(&sorted).rendered();
    assert_eq!(expected.len(), 2);
    for_each_permutation(events.len(), |order| {
        let mut room = Room::new();
        for index in order {
            room.apply(&events[*index]);
        }
        assert_eq!(room.rendered(), expected, "in the order {order:?}");
    });
}

#[test]
fn calls_kept_up_read_as_calls_taken_at_once_whoever_ends_them() {
    let events = [
        ring("$early", ALICE, 500, "$a_in", ME),
        state_join("$a_in", ALICE, 1_000, "ALICE", HOUR),
        cleared("$kick", BOB, 2_000, ALICE, "ALICE"),
        state_join("$b_in", BOB, 3_000, "BOB", HOUR),
        ring("$b_ring", BOB, 3_100, "$b_in", ME),
        decline("$b_no", ME, 3_000, "$b_ring"),
        ring("$stale", ALICE, 5_000, "$a_in", ME),
    ];
    let mut sorted = events.clone();
    sorted.sort_by_key(|event| event["origin_server_ts"].as_u64());
    let expected = Room::with(&sorted).rendered();
    assert_eq!(expected.len(), 2);
    for_each_permutation(events.len(), |order| {
        let mut room = Room::new();
        for index in order {
            room.apply(&events[*index]);
        }
        assert_eq!(room.rendered(), expected, "in the order {order:?}");
    });
}

/// Each call: a join, a ring and a leave, `HOUR` apart.
fn calls(first: u64, count: u64) -> Vec<Value> {
    (first..first + count)
        .flat_map(|call| {
            let at = call * HOUR;
            let joined = format!("$in_{call}");
            [
                join(&joined, ALICE, at, "ALICE"),
                ring(&format!("$ring_{call}"), ALICE, at + 10, &joined, ME),
                leave(&format!("$out_{call}"), ALICE, at + 1_000, "ALICE"),
            ]
        })
        .collect()
}

#[test]
fn keeping_calls_up_takes_only_the_events_of_the_calls_that_change() {
    let mut room = Room::with(&calls(100, 50));
    let taken = |room: &Room| room.aggregator.call_events_taken();
    assert_eq!(
        taken(&room),
        150,
        "events that come in order are taken once"
    );

    // History brings older calls, page by page.
    for page in (0..10).rev() {
        let before = taken(&room);
        for event in calls(page * 10, 10).iter().rev() {
            room.apply(event);
        }
        assert!(
            taken(&room) - before <= 30 * 3,
            "a page took {} events",
            taken(&room) - before,
        );
    }
    assert_eq!(shown(&room).len(), 150);

    // A member that turns up in a call long gone takes that call again.
    for event in [
        leave("$late_out", BOB, 120 * HOUR + 600, "BOB"),
        join("$late_in", BOB, 120 * HOUR + 500, "BOB"),
    ] {
        let before = taken(&room);
        room.apply(&event);
        assert!(taken(&room) - before <= 5, "took {}", taken(&room) - before);
    }
    let MessageContent::Call { call } = room.message("$in_120").content else {
        panic!("no call");
    };
    assert_eq!(call.participants.len(), 2);

    // A long call renewed many times takes each renewal once.
    let before = taken(&room);
    let start = 200 * HOUR;
    for renewal in 0..300 {
        room.apply(&join(
            &format!("$renewal_{renewal}"),
            ALICE,
            start + renewal * 60_000,
            "ALICE",
        ));
    }
    assert_eq!(taken(&room) - before, 300);
}

/// The history of calls across rooms draws each room's calls from its events
/// at once, and has to read them as the room's timeline shows them.
#[test]
fn calls_drawn_at_once_are_those_the_timeline_shows() {
    let mut events = calls(0, 3);
    events.extend([
        state_join("$a_in", ALICE, 10 * HOUR, "ALICE", 11 * HOUR),
        ring("$a_ring", ALICE, 10 * HOUR + 10, "$a_in", ME),
        decline("$a_no", ME, 10 * HOUR + 20, "$a_ring"),
        state_leave("$a_out", ALICE, 10 * HOUR + 30, "ALICE"),
        join("$b_in", BOB, 12 * HOUR, "BOB"),
        join("$me_in", ME, 12 * HOUR + 5, "MINE"),
        leave("$me_out", ME, 12 * HOUR + 50, "MINE"),
        join("$open", ALICE, 20 * HOUR, "ALICE"),
    ]);
    let mut shuffled = events.clone();
    shuffled.reverse();
    let room = Room::with(&shuffled);

    let drawn = calls_of(events.iter());

    let mut anchors: Vec<String> = drawn
        .iter()
        .map(|session| session.anchor.to_string())
        .collect();
    anchors.sort();
    assert_eq!(anchors, shown(&room));
    assert_eq!(drawn.len(), 6);
    for session in &drawn {
        let Some(ItemContent::Call(call)) = room
            .item(&ItemId::Event(session.anchor.clone()))
            .map(|item| item.content)
        else {
            panic!("{} shows no call", session.anchor);
        };
        assert_eq!(call.session, *session);
        assert_eq!(
            session.outcome(user(ME), room.power_levels.as_ref(), room.is_direct),
            call.outcome,
        );
    }
}

#[test]
fn an_open_call_runs_out_with_its_last_membership_or_its_last_ring() {
    let open_until = |events: &[Value]| {
        room_calls_of(events.iter())
            .open_until
            .map(|until| u64::from(until.0))
    };
    let joined = [
        state_join("$a", ALICE, 10 * HOUR, "ALICE", HOUR),
        state_join("$b", BOB, 10 * HOUR + 5, "BOB", 2 * HOUR),
    ];
    assert_eq!(open_until(&joined), Some(12 * HOUR + 5));
    let rung = [
        ring("$first", ALICE, 10 * HOUR, "$nobody", ME),
        ring("$again", ALICE, 10 * HOUR + 30_000, "$nobody", ME),
    ];
    assert_eq!(open_until(&rung), Some(10 * HOUR + 120_000));
    let left = [
        state_join("$a", ALICE, 10 * HOUR, "ALICE", HOUR),
        state_leave("$out", ALICE, 10 * HOUR + 10, "ALICE"),
    ];
    assert_eq!(open_until(&left), None);
}

/// Alice calls me from her device, hangs up, and calls again from it with a
/// notification that references the membership of her first call, as
/// Element Call does when opened on a device whose membership just ended.
fn alices_second_call_referencing_her_first(between: &[Value]) -> Vec<Value> {
    let mut events = vec![
        state_join("$a_in", ALICE, 1_000, "ALICE", HOUR),
        ring("$ring", ALICE, 1_100, "$a_in", ME),
        state_leave("$a_out", ALICE, 2_000, "ALICE"),
        state_join("$a_again", ALICE, 3_000, "ALICE", HOUR),
        ring("$ring_again", ALICE, 3_230, "$a_in", ME),
    ];
    events.extend_from_slice(between);
    events.push(state_leave("$a_out_again", ALICE, 60_000, "ALICE"));
    events
}

#[test]
fn a_ring_referencing_the_membership_its_device_ended_is_missed_in_the_call_it_rang_for() {
    let room = Room::with(&alices_second_call_referencing_her_first(&[]));

    assert_eq!(shown(&room), ["$a_again", "$a_in"]);
    assert_eq!(outcome(&room, "$a_in"), CallOutcome::Missed);
    assert_eq!(outcome(&room, "$a_again"), CallOutcome::Missed);
}

#[test]
fn a_ring_referencing_the_membership_its_device_ended_is_declined_in_the_call_it_rang_for() {
    let events =
        alices_second_call_referencing_her_first(&[decline("$no", ME, 4_000, "$ring_again")]);
    let room = Room::with(&events);

    assert_eq!(outcome(&room, "$a_in"), CallOutcome::Missed);
    assert_eq!(outcome(&room, "$a_again"), CallOutcome::DeclinedByUser);
    let expected = room.rendered();
    for_each_permutation(events.len(), |order| {
        let mut room = Room::new();
        for index in order {
            room.apply(&events[*index]);
        }
        assert_eq!(room.rendered(), expected, "in the order {order:?}");
    });
}

#[test]
fn a_ring_referencing_an_ended_membership_stays_with_it_while_its_device_is_not_in_the_call() {
    let room = Room::with(&[
        state_join("$a_in", ALICE, 1_000, "ALICE", HOUR),
        ring("$ring", ALICE, 1_100, "$a_in", ME),
        state_leave("$a_out", ALICE, 2_000, "ALICE"),
        state_join("$a_other", ALICE, 3_000, "OTHER", HOUR),
        ring("$ring_again", ALICE, 3_230, "$a_in", ME),
        decline("$no", ME, 4_000, "$ring_again"),
        state_leave("$a_other_out", ALICE, 60_000, "OTHER"),
    ]);

    assert_eq!(outcome(&room, "$a_in"), CallOutcome::DeclinedByUser);
    assert_eq!(outcome(&room, "$a_other"), CallOutcome::Ended);
}

#[test]
fn a_ring_referencing_an_ended_membership_of_someone_else_stays_with_it() {
    let room = Room::with(&[
        state_join("$b_in", BOB, 1_000, "BOB", HOUR),
        state_leave("$b_out", BOB, 2_000, "BOB"),
        state_join("$b_again", BOB, 3_000, "BOB", HOUR),
        ring("$alices_ring", ALICE, 3_230, "$b_in", ME),
        decline("$no", ME, 4_000, "$alices_ring"),
        state_leave("$b_out_again", BOB, 60_000, "BOB"),
    ]);

    assert_eq!(outcome(&room, "$b_in"), CallOutcome::DeclinedByUser);
    assert_eq!(outcome(&room, "$b_again"), CallOutcome::Ended);
}
