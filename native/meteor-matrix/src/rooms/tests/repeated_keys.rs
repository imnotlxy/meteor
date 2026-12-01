//! Account data that names two types is no event: nothing parsing it whole
//! takes it, so it is not filed under the second type either, where it would
//! stand in for what the account really has there.

use super::{BOB, Fixture, ROOM, TestResult, received_at, room_id, text};
use ruma::{
    events::{GlobalAccountDataEventType, RoomAccountDataEventType},
    serde::Raw,
};
use serde_json::{Value, json, value::RawValue};
use std::sync::Arc;

/// As it came off the wire: a `Value` would have merged the keys.
fn wire<T>(event: &str) -> Result<Raw<T>, serde_json::Error> {
    Ok(Raw::from_json(RawValue::from_string(event.to_owned())?))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ignore_list_under_a_repeated_type_leaves_the_ignored_ignored() -> TestResult {
    let fixture = Fixture::new("repeated-global-type").await?;
    fixture
        .global_data(
            "m.ignored_user_list",
            json!({ "ignored_users": { BOB: {} } }),
        )
        .await?;
    fixture
        .joined(ROOM, vec![text("$hidden", "hidden")])
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?, None);

    let mut batch = fixture.next_batch(json!({}))?;
    batch.account_data = vec![wire(
        r#"{"type":"com.example.other","type":"m.ignored_user_list","content":{"ignored_users":{}}}"#,
    )?];
    fixture.model.apply(Arc::new(batch), received_at()).await?;

    let stored = fixture
        .store
        .read(|tx| tx.account_data(&GlobalAccountDataEventType::IgnoredUserList))
        .await?
        .ok_or("the ignore list is gone")?;
    assert!(stored.json().get().contains(BOB), "{}", stored.json());
    assert_eq!(fixture.preview_event(ROOM)?, None);
    assert_eq!(fixture.counts(ROOM)?, (0, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn room_account_data_under_a_repeated_type_is_not_kept() -> TestResult {
    let fixture = Fixture::new("repeated-room-type").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;

    let mut batch = fixture.next_batch(json!({ "rooms": { ROOM: {} } }))?;
    let room = batch.rooms.entry(room_id(ROOM)).or_default();
    room.account_data = vec![wire(
        r#"{"type":"com.example.other","type":"m.tag","content":{"tags":{"m.favourite":{}}}}"#,
    )?];
    fixture.model.apply(Arc::new(batch), received_at()).await?;

    let room = room_id(ROOM);
    let stored = fixture
        .store
        .read(move |tx| tx.room_account_data(&room, &RoomAccountDataEventType::Tag))
        .await?;
    assert!(stored.is_none(), "{stored:?}");
    let row = fixture.row(ROOM)?;
    assert!(
        row.get("favouriteOrder").is_none_or(Value::is_null),
        "{row}"
    );
    Ok(())
}
