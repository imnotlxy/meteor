use super::*;
use ruma::{EventId, owned_event_id, owned_user_id};
use serde_json::{Value, json};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn ts(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(ms))
}

fn raw(event: Value) -> Result<Raw<AnySyncTimelineEvent>, serde_json::Error> {
    Ok(Raw::from_json(serde_json::value::to_raw_value(&event)?))
}

fn member_event(event_id: &str, origin: u64, duration: u64) -> Value {
    json!({
        "type": "org.matrix.msc4143.rtc.member",
        "event_id": event_id,
        "sender": "@alice:localhost",
        "origin_server_ts": origin,
        "msc4354_sticky": { "duration_ms": duration },
        "content": { "msc4354_sticky_key": "device", "slot_id": "m.call#ROOM" },
    })
}

fn parsed(event: Value, received_at: u64) -> Result<StickyEvent, Box<dyn std::error::Error>> {
    StickyEvent::parse(&raw(event)?, ts(received_at), Arrival::StickyEvents)
        .ok_or_else(|| "not sticky".into())
}

fn sticky(event_id: &str, origin: u64, duration: u64) -> StickyEvent {
    StickyEvent {
        event_id: match EventId::parse(event_id) {
            Ok(event_id) => event_id,
            Err(error) => panic!("{error}"),
        },
        sender: owned_user_id!("@alice:localhost"),
        event_type: "m.rtc.member".to_owned(),
        sticky_key: Some("device".to_owned()),
        origin_server_ts: ts(origin),
        duration_ms: duration,
        expires_at: ts(origin + duration.min(3_600_000)),
    }
}

#[test]
fn the_unstable_fields_servers_send_make_an_event_sticky() -> TestResult {
    let mut event = member_event("$a", 1_000, 600_000);
    event["unsigned"] = json!({ "msc4354_sticky_duration_ttl_ms": 300_000 });

    let event = parsed(event, 50_000)?;

    assert_eq!(event.event_id, owned_event_id!("$a"));
    assert_eq!(event.event_type, "org.matrix.msc4143.rtc.member");
    assert_eq!(event.sticky_key.as_deref(), Some("device"));
    assert_eq!(event.duration_ms, 600_000);
    assert_eq!(event.expires_at, ts(350_000));
    Ok(())
}

#[test]
fn the_stable_fields_are_read_too() -> TestResult {
    let event = json!({
        "type": "m.rtc.member",
        "event_id": "$a",
        "sender": "@alice:localhost",
        "origin_server_ts": 1_000,
        "sticky": { "duration_ms": 600_000 },
        "unsigned": { "sticky_duration_remaining_ms": 200_000 },
        "content": { "sticky_key": "device" },
    });

    let event = parsed(event, 10_000)?;

    assert_eq!(event.sticky_key.as_deref(), Some("device"));
    assert_eq!(event.expires_at, ts(210_000));
    Ok(())
}

#[test]
fn an_event_without_a_positive_duration_is_not_sticky() -> TestResult {
    let mut plain = member_event("$a", 1_000, 1);
    plain
        .as_object_mut()
        .map(|event| event.remove("msc4354_sticky"));
    let zero = member_event("$b", 1_000, 0);
    let redacted = json!({
        "type": "m.rtc.member", "event_id": "$c", "sender": "@alice:localhost",
        "origin_server_ts": 1_000, "content": {},
    });

    for event in [plain, zero, redacted] {
        assert_eq!(
            StickyEvent::parse(&raw(event)?, ts(2_000), Arrival::StickyEvents),
            None
        );
    }
    Ok(())
}

#[test]
fn without_a_remaining_duration_stickiness_counts_from_when_it_was_sent() -> TestResult {
    let event = parsed(member_event("$a", 1_000, 600_000), 90_000)?;

    assert_eq!(event.expires_at, ts(601_000));
    Ok(())
}

#[test]
fn elsewhere_only_the_remaining_duration_tells_that_an_event_is_still_sticky() -> TestResult {
    let sent_by_a_clock_ahead = member_event("$a", 3_600_000 + 5_000, 600_000);
    let mut still_sticky = member_event("$b", 1_000, 600_000);
    still_sticky["unsigned"] = json!({ "msc4354_sticky_duration_ttl_ms": 300_000 });

    let expired = StickyEvent::parse(&raw(sent_by_a_clock_ahead)?, ts(10_000), Arrival::Elsewhere)
        .ok_or("not sent sticky")?;
    let still_sticky = StickyEvent::parse(&raw(still_sticky)?, ts(10_000), Arrival::Elsewhere)
        .ok_or("not sent sticky")?;

    assert!(!expired.is_sticky_at(ts(10_000)));
    assert_eq!(still_sticky.expires_at, ts(310_000));
    Ok(())
}

#[test]
fn a_send_time_in_the_future_counts_from_arrival() -> TestResult {
    let event = parsed(member_event("$a", 5_000_000, 600_000), 1_000)?;

    assert_eq!(event.expires_at, ts(601_000));
    Ok(())
}

#[test]
fn no_event_stays_sticky_longer_than_an_hour() -> TestResult {
    let long = parsed(member_event("$a", 0, 86_400_000), 0)?;
    let mut told = member_event("$b", 0, 86_400_000);
    told["unsigned"] = json!({ "msc4354_sticky_duration_ttl_ms": 86_400_000 });
    let told = parsed(told, 0)?;

    assert_eq!(long.expires_at, ts(3_600_000));
    assert_eq!(told.expires_at, ts(3_600_000));
    assert_eq!(long.duration_ms, 86_400_000);
    Ok(())
}

#[test]
fn an_event_is_sticky_until_it_expires_and_no_longer() {
    let event = sticky("$a", 1_000, 1_000);

    assert!(event.is_sticky_at(ts(1_999)));
    assert!(!event.is_sticky_at(ts(2_000)));
}

#[test]
fn a_sticky_key_that_is_no_string_puts_the_event_outside_the_map() -> TestResult {
    let mut event = member_event("$a", 1_000, 600_000);
    event["content"] = json!({ "msc4354_sticky_key": 7 });

    assert_eq!(parsed(event, 1_000)?.key(), None);
    Ok(())
}

#[test]
fn the_later_intended_expiry_wins_whatever_was_sent_first() {
    let earlier_but_longer = sticky("$a", 1_000, 10_000);
    let later_but_shorter = sticky("$b", 5_000, 1_000);

    assert!(earlier_but_longer.outranks(&later_but_shorter));
    assert!(!later_but_shorter.outranks(&earlier_but_longer));
}

#[test]
fn of_two_meant_to_expire_alike_the_greater_event_id_wins() {
    let lower = sticky("$A", 1_000, 1_000);
    let greater = sticky("$Z", 1_500, 500);

    assert!(greater.outranks(&lower));
    assert!(!lower.outranks(&greater));
}

#[test]
fn the_map_holds_the_same_entry_whatever_order_events_come_in() {
    let now = ts(2_000);
    let events = [
        sticky("$a", 1_000, 600_000),
        sticky("$c", 1_200, 600_000),
        sticky("$b", 1_100, 600_000),
    ];

    let forward = ephemeral_map(&events, now);
    let backward = ephemeral_map(events.iter().rev(), now);

    let winner = |map: &BTreeMap<EphemeralKey, &StickyEvent>| {
        map.values()
            .map(|event| event.event_id.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(winner(&forward), vec![owned_event_id!("$c")]);
    assert_eq!(winner(&forward), winner(&backward));
}

#[test]
fn keys_differ_by_sender_type_and_sticky_key() {
    let now = ts(2_000);
    let base = sticky("$a", 1_000, 600_000);
    let other_sender = StickyEvent {
        event_id: owned_event_id!("$b"),
        sender: owned_user_id!("@bob:localhost"),
        ..base.clone()
    };
    let other_type = StickyEvent {
        event_id: owned_event_id!("$c"),
        event_type: "m.rtc.invite".to_owned(),
        ..base.clone()
    };
    let other_key = StickyEvent {
        event_id: owned_event_id!("$d"),
        sticky_key: Some("laptop".to_owned()),
        ..base.clone()
    };
    let unkeyed = StickyEvent {
        event_id: owned_event_id!("$e"),
        sticky_key: None,
        ..base.clone()
    };

    let map = ephemeral_map(
        [&base, &other_sender, &other_type, &other_key, &unkeyed],
        now,
    );

    assert_eq!(map.len(), 4);
}

#[test]
fn an_expired_winner_leaves_what_it_outranked() {
    let short_but_later = StickyEvent {
        expires_at: ts(3_000),
        ..sticky("$b", 2_000, 600_000)
    };
    let earlier = sticky("$a", 1_000, 600_000);

    let before = ephemeral_map([&earlier, &short_but_later], ts(2_500));
    let after = ephemeral_map([&earlier, &short_but_later], ts(3_000));

    let only = |map: BTreeMap<EphemeralKey, &StickyEvent>| {
        map.into_values()
            .map(|event| event.event_id.clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(only(before), vec![owned_event_id!("$b")]);
    assert_eq!(only(after), vec![owned_event_id!("$a")]);
}

#[test]
fn the_next_expiry_is_the_soonest_still_ahead() {
    let events = [
        sticky("$a", 0, 1_000),
        sticky("$b", 0, 5_000),
        sticky("$c", 0, 3_000),
    ];

    assert_eq!(next_expiry(&events, ts(1_000)), Some(ts(3_000)));
    assert_eq!(next_expiry(&events, ts(5_000)), None);
}

#[test]
fn an_encrypted_event_keeps_its_key_in_the_ciphertext() -> TestResult {
    let mut encrypted = member_event("$a", 1_000, 600_000);
    encrypted["type"] = json!("m.room.encrypted");
    encrypted["content"] = json!({ "algorithm": "m.megolm.v1.aes-sha2", "ciphertext": "x" });
    let encrypted = parsed(encrypted, 1_000)?;

    let clear = serde_json::value::to_raw_value(&json!({ "msc4354_sticky_key": "device" }))?;

    assert_eq!(encrypted.key(), None);
    assert_eq!(sticky_key_of(&clear).as_deref(), Some("device"));
    Ok(())
}
