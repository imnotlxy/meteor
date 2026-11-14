use super::*;
use crate::crypto::{
    Round,
    test_server::{ALICE, BOB, TestDevice},
};
use crate::rtc::testing::{Fixture, ROOM};
use meteor_net::testing::Route;
use ruma::{owned_event_id, room_id};
use serde_json::{Value, json};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const MEMBER: &str = "org.matrix.msc4143.rtc.member";

fn ts(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(ruma::UInt::new_saturating(ms))
}

fn raw<T>(value: Value) -> Raw<T> {
    match serde_json::value::to_raw_value(&value) {
        Ok(json) => Raw::from_json(json),
        Err(error) => panic!("{error}"),
    }
}

fn member_content(sticky_key: &str) -> Raw<AnyMessageLikeEventContent> {
    raw(json!({ "msc4354_sticky_key": sticky_key, "slot_id": "m.call#ROOM" }))
}

fn synced_member(event_id: &str, origin: u64, sticky: bool) -> Value {
    let mut event = json!({
        "type": MEMBER,
        "event_id": event_id,
        "sender": ALICE,
        "room_id": ROOM,
        "origin_server_ts": origin,
        "content": { "msc4354_sticky_key": "device" },
    });
    if sticky {
        event["msc4354_sticky"] = json!({ "duration_ms": 600_000 });
    }
    event
}

/// A server that sends what it is given as `$sent`, sticky or not.
fn sending_server(fixture: &Fixture, sticky: bool) {
    fixture.script(move |line, _| {
        if line.contains("/send/") {
            Some(Route::ok(json!({ "event_id": "$sent" })))
        } else if line.contains("/event/") {
            Some(Route::ok(synced_member("$sent", 1, sticky)))
        } else {
            None
        }
    });
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sticky_event_goes_out_with_the_unstable_duration_and_is_read_back() -> TestResult {
    let fixture = Fixture::new().await;
    sending_server(&fixture, true);

    let sent = fixture
        .rtc
        .sticky
        .send(
            room_id!("!room:localhost"),
            MEMBER,
            member_content("device"),
            Duration::from_secs(600),
        )
        .await?;

    assert_eq!(sent, owned_event_id!("$sent"));
    let sends = fixture.lines("/send/");
    assert_eq!(sends.len(), 1);
    assert!(
        sends[0].contains("?org.matrix.msc4354.sticky_duration_ms=600000 "),
        "{sends:?}"
    );
    assert_eq!(fixture.lines("/event/$sent").len(), 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_the_server_did_not_make_sticky_is_told_apart() {
    let fixture = Fixture::new().await;
    sending_server(&fixture, false);

    let sent = fixture
        .rtc
        .sticky
        .send(
            room_id!("!room:localhost"),
            MEMBER,
            member_content("device"),
            Duration::from_secs(600),
        )
        .await;

    assert!(
        matches!(&sent, Err(StickyError::NotHonoured(event_id)) if event_id == "$sent"),
        "{sent:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sticky_event_needs_a_duration() {
    let fixture = Fixture::new().await;

    let sent = fixture
        .rtc
        .sticky
        .send(
            room_id!("!room:localhost"),
            MEMBER,
            member_content("device"),
            Duration::ZERO,
        )
        .await;

    assert!(matches!(sent, Err(StickyError::NoDuration)), "{sent:?}");
    assert!(fixture.lines("/send/").is_empty());
}

fn row(event_id: &str, origin: u64, sticky_key: Option<&str>) -> StickyEventRow {
    let event = synced_member(event_id, origin, true);
    let parsed = match StickyEvent::parse(&raw(event.clone()), ts(origin), Arrival::StickyEvents) {
        Some(parsed) => parsed,
        None => panic!("not sticky"),
    };
    StickyEventRow {
        room_id: room_id!("!room:localhost").to_owned(),
        event_id: parsed.event_id,
        sender: parsed.sender,
        event_type: parsed.event_type,
        sticky_key: sticky_key.map(str::to_owned),
        origin_server_ts: parsed.origin_server_ts,
        duration_ms: parsed.duration_ms,
        expires_at: parsed.expires_at,
        raw: raw(event),
        clear: None,
    }
}

#[test]
fn the_map_has_the_winner_of_each_key_whatever_the_rows_order() {
    let rows = vec![
        row("$newer", 2_000, Some("device")),
        row("$older", 1_000, Some("device")),
        row("$other", 1_000, Some("laptop")),
        row("$unkeyed", 1_000, None),
    ];
    let reversed = rows.iter().rev().cloned().collect();

    for rows in [rows, reversed] {
        let map = map_of(rows, ts(3_000));

        let winners: Vec<_> = map
            .entries
            .values()
            .map(|entry| entry.event.event_id.as_str().to_owned())
            .collect();
        assert_eq!(winners, ["$newer", "$other"]);
        assert_eq!(map.next_expiry, Some(ts(601_000)));
        assert_eq!(map.undecrypted, 0);
    }
}

/// Bob's device, which encrypts for the room with a key Alice has yet to
/// take in.
async fn encrypting_bob(fixture: &Fixture) -> TestDevice {
    let alice_keys = fixture.device.outgoing.send_pending().await;
    assert!(alice_keys.is_ok(), "{alice_keys:?}");
    let bob = TestDevice::new(&fixture.server, BOB, "BOB").await;
    let bob_keys = bob.outgoing.send_pending().await;
    assert!(bob_keys.is_ok(), "{bob_keys:?}");
    bob
}

async fn encrypted_member(bob: &TestDevice) -> Result<Value, Box<dyn std::error::Error>> {
    let content = raw(json!({ "msc4354_sticky_key": "bob-device" }));
    let guard = bob.driver.guard().await?;
    let encrypted = guard
        .encrypt_room_event_raw(room_id!("!room:localhost"), MEMBER, &content)
        .await?;
    let now = u64::from(MilliSecondsSinceUnixEpoch::now().get());
    Ok(json!({
        "type": "m.room.encrypted",
        "event_id": "$encrypted",
        "sender": BOB,
        "origin_server_ts": now,
        "msc4354_sticky": { "duration_ms": 600_000 },
        "content": serde_json::from_str::<Value>(encrypted.content.json().get())?,
    }))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_sticky_event_joins_the_map_once_its_key_comes() -> TestResult {
    let fixture = Fixture::new().await;
    let bob = encrypting_bob(&fixture).await;
    let room = room_id!("!room:localhost");
    bob.send_room_key(ALICE, room).await;
    let event = encrypted_member(&bob).await?;
    let received_at = MilliSecondsSinceUnixEpoch::now();
    let parsed = StickyEvent::parse(&raw(event.clone()), received_at, Arrival::StickyEvents)
        .ok_or("not sticky")?;
    let row_sender = parsed.sender.clone();
    let row = StickyEventRow {
        room_id: room_id!("!room:localhost").to_owned(),
        event_id: parsed.event_id,
        sender: parsed.sender,
        event_type: parsed.event_type,
        sticky_key: parsed.sticky_key,
        origin_server_ts: parsed.origin_server_ts,
        duration_ms: parsed.duration_ms,
        expires_at: parsed.expires_at,
        raw: raw(event),
        clear: None,
    };
    let store = &fixture.device.state;
    store
        .write_replayable(move |tx| tx.put_sticky_event(&row).map(|_| ()))
        .await?;
    let sticky = &fixture.rtc.sticky;

    let before = sticky.decrypt_waiting(&BTreeSet::new()).await;
    let undecrypted = sticky.map(room, MilliSecondsSinceUnixEpoch::now()).await?;
    let mut e2ee = fixture.device.e2ee_sync().await;
    assert!(matches!(e2ee.round().await, Ok(Round::Applied(_))));
    let after = sticky.decrypt_waiting(&BTreeSet::new()).await;
    let decrypted = sticky.map(room, MilliSecondsSinceUnixEpoch::now()).await?;

    assert!(before.is_empty());
    assert_eq!(undecrypted.undecrypted, 1);
    assert_eq!(
        undecrypted.undecrypted_senders.iter().collect::<Vec<_>>(),
        [&row_sender]
    );
    assert!(undecrypted.entries.is_empty());
    assert_eq!(after, BTreeSet::from([room.to_owned()]));
    assert_eq!(decrypted.undecrypted, 0);
    let entry = decrypted
        .entries
        .get(&EphemeralKey {
            sender: BOB.try_into()?,
            event_type: MEMBER.to_owned(),
            sticky_key: "bob-device".to_owned(),
        })
        .ok_or("no entry for Bob's device")?;
    assert_eq!(
        entry.raw.get_field::<String>("type")?.as_deref(),
        Some(MEMBER)
    );
    // As it came, for telling which device sent it.
    let encrypted = entry
        .encrypted
        .as_ref()
        .ok_or("the encrypted event is gone")?;
    assert_eq!(
        encrypted.get_field::<String>("type")?.as_deref(),
        Some("m.room.encrypted")
    );
    Ok(())
}
