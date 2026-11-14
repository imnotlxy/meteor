//! Sticky events as sync brings them into the store.

use super::{BOB, Fixture, event, joined_room, received_at, room_id, update};
use meteor_store::StickyEventRow;
use ruma::{MilliSecondsSinceUnixEpoch, OwnedEventId, UInt};
use serde_json::{Value, json};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const ROOM: &str = "!room:localhost";
const MEMBER: &str = "org.matrix.msc4143.rtc.member";

fn sticky_member(id: &str, sticky_key: &str) -> Value {
    let mut member = event(BOB, id, MEMBER, json!({ "msc4354_sticky_key": sticky_key }));
    member["origin_server_ts"] = json!(u64::from(received_at().get()));
    member["msc4354_sticky"] = json!({ "duration_ms": 600_000 });
    member["unsigned"] = json!({ "msc4354_sticky_duration_ttl_ms": 600_000 });
    member
}

/// As servers send an event no longer sticky: the sticky object stays, the
/// remaining duration goes.
fn expired_member(id: &str, sticky_key: &str) -> Value {
    let mut member = sticky_member(id, sticky_key);
    member["unsigned"] = json!({});
    member
}

fn sticky_extension(events: Vec<Value>) -> Value {
    json!({ "extensions": { "org.matrix.msc4354.sticky_events": {
        "rooms": { ROOM: { "events": events } },
    } } })
}

async fn stored(fixture: &Fixture) -> Result<Vec<StickyEventRow>, Box<dyn std::error::Error>> {
    let now = received_at();
    Ok(fixture
        .store
        .read(move |tx| tx.sticky_events(&room_id(ROOM), now))
        .await?)
}

fn ids(rows: Vec<StickyEventRow>) -> Vec<OwnedEventId> {
    rows.into_iter().map(|row| row.event_id).collect()
}

fn later(ms: u64) -> MilliSecondsSinceUnixEpoch {
    MilliSecondsSinceUnixEpoch(UInt::new_saturating(u64::from(received_at().get()) + ms))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sticky_events_of_the_extension_and_of_the_timeline_are_kept() -> TestResult {
    let fixture = Fixture::new("sticky-kept").await?;
    fixture.sync_room(ROOM, joined_room(Vec::new())).await?;

    let from_extension = fixture
        .sync(sticky_extension(vec![sticky_member("$a", "one")]))
        .await?;
    let from_timeline = fixture
        .sync_room(ROOM, update(vec![sticky_member("$b", "two")]))
        .await?;

    assert!(from_extension.sticky_rooms.contains(&room_id(ROOM)));
    assert!(from_timeline.sticky_rooms.contains(&room_id(ROOM)));
    let rows = stored(&fixture).await?;
    assert_eq!(rows[0].sticky_key.as_deref(), Some("one"));
    assert_eq!(rows[0].event_type, MEMBER);
    assert_eq!(rows[0].expires_at, later(600_000));
    assert_eq!(
        ids(rows),
        vec![OwnedEventId::try_from("$a")?, OwnedEventId::try_from("$b")?]
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_coming_again_changes_nothing() -> TestResult {
    let fixture = Fixture::new("sticky-again").await?;
    fixture
        .sync_room(ROOM, joined_room(vec![sticky_member("$a", "one")]))
        .await?;

    let again = fixture
        .sync(sticky_extension(vec![sticky_member("$a", "one")]))
        .await?;

    assert!(again.sticky_rooms.is_empty());
    assert_eq!(stored(&fixture).await?.len(), 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn plain_events_are_not_kept() -> TestResult {
    let fixture = Fixture::new("sticky-plain").await?;

    let outcome = fixture
        .sync_room(
            ROOM,
            joined_room(vec![event(
                BOB,
                "$plain",
                MEMBER,
                json!({ "msc4354_sticky_key": "one" }),
            )]),
        )
        .await?;

    assert!(outcome.sticky_rooms.is_empty());
    assert!(stored(&fixture).await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_takes_a_sticky_event_away() -> TestResult {
    let fixture = Fixture::new("sticky-redacted").await?;
    fixture
        .sync_room(ROOM, joined_room(vec![sticky_member("$a", "one")]))
        .await?;

    let redaction = event(
        BOB,
        "$redaction",
        "m.room.redaction",
        json!({ "redacts": "$a" }),
    );
    let outcome = fixture.sync_room(ROOM, update(vec![redaction])).await?;

    assert!(outcome.sticky_rooms.contains(&room_id(ROOM)));
    assert!(stored(&fixture).await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn expired_sticky_events_go_with_a_later_response() -> TestResult {
    let fixture = Fixture::new("sticky-expired").await?;
    fixture
        .sync_room(ROOM, joined_room(vec![sticky_member("$a", "one")]))
        .await?;

    fixture
        .sync_received_at(json!({ "rooms": {} }), later(600_000))
        .await?;

    let left = fixture
        .store
        .read(|tx| tx.sticky_events(&room_id(ROOM), MilliSecondsSinceUnixEpoch(UInt::MIN)))
        .await?;
    assert!(left.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_timeline_event_without_a_remaining_duration_is_not_sticky_again() -> TestResult {
    let fixture = Fixture::new("sticky-no-ttl").await?;

    let from_timeline = fixture
        .sync_room(ROOM, joined_room(vec![expired_member("$a", "one")]))
        .await?;
    let from_extension = fixture
        .sync(sticky_extension(vec![expired_member("$b", "two")]))
        .await?;

    assert!(from_timeline.sticky_rooms.is_empty());
    assert!(from_extension.sticky_rooms.contains(&room_id(ROOM)));
    assert_eq!(
        ids(stored(&fixture).await?),
        vec![OwnedEventId::try_from("$b")?]
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_copy_takes_a_sticky_event_away() -> TestResult {
    let fixture = Fixture::new("sticky-redacted-copy").await?;
    fixture
        .sync_room(ROOM, joined_room(vec![sticky_member("$a", "one")]))
        .await?;

    let mut copy = event(BOB, "$a", MEMBER, json!({}));
    copy["unsigned"] = json!({ "redacted_because": event(
        BOB,
        "$redaction",
        "m.room.redaction",
        json!({ "redacts": "$a" }),
    ) });
    let outcome = fixture.sync_room(ROOM, update(vec![copy])).await?;

    assert!(outcome.sticky_rooms.contains(&room_id(ROOM)));
    assert!(stored(&fixture).await?.is_empty());
    Ok(())
}
