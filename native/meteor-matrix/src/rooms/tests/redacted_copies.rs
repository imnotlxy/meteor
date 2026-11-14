//! What a redaction left of an event replaces the event, wherever the copy
//! comes from and whatever else came with it. History and the original
//! copies are in `backfill.rs`.

use super::{
    BOB, Fixture, ROOM, TestResult, edit_by, encrypted, event, redacted_copy, redaction, room_id,
    text, update,
};
use meteor_store::StoredEvent;
use ruma::EventId;
use serde_json::json;

async fn stored(fixture: &Fixture, id: &str) -> Result<StoredEvent, Box<dyn std::error::Error>> {
    let room = room_id(ROOM);
    let event_id = EventId::parse(id)?;
    let event = fixture
        .store
        .read(move |tx| tx.event(&room, &event_id))
        .await?;
    Ok(event.ok_or("no event")?)
}

async fn timeline(fixture: &Fixture) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    let room = room_id(ROOM);
    let events = fixture
        .store
        .read(move |tx| {
            let mut ids = Vec::new();
            for chunk in tx.chunks(&room)? {
                ids.extend(tx.chunk_events(&room, chunk.chunk_id)?);
            }
            Ok(ids)
        })
        .await?;
    Ok(events.iter().map(ToString::to_string).collect())
}

/// One message before a decrypted one.
async fn with_decrypted_secret(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), encrypted("$secret")])
        .await?;
    fixture
        .decrypt(
            ROOM,
            "$secret",
            "m.room.message",
            json!({ "msgtype": "m.text", "body": "secret" }),
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("secret"));
    assert_eq!(fixture.counts(ROOM)?, (2, 0));
    Ok(fixture)
}

async fn assert_secret_gone(fixture: &Fixture) -> TestResult {
    let event = stored(fixture, "$secret").await?;
    assert!(event.redacted);
    assert!(event.decrypted.is_none());
    assert_eq!(event.utd_session_id, None);
    assert!(!event.raw.json().get().contains("ciphertext"));
    Ok(())
}

fn secret_copy() -> serde_json::Value {
    redacted_copy(BOB, "$secret", "m.room.encrypted")
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_takes_what_decrypting_gave_off_the_disk_at_once() -> TestResult {
    let fixture = with_decrypted_secret("redaction-scrubs-decrypted").await?;

    fixture
        .joined(ROOM, vec![redaction("$removal", "$secret")])
        .await?;

    assert_secret_gone(&fixture).await?;
    let left = stored(&fixture, "$secret").await?;
    assert!(left.raw.json().get().contains("redacted_because"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_takes_the_words_of_a_plain_message_off_the_disk() -> TestResult {
    let fixture = Fixture::new("redaction-scrubs-plain").await?;
    fixture
        .joined(ROOM, vec![text("$a", "my words"), text("$b", "others")])
        .await?;

    fixture
        .joined(ROOM, vec![redaction("$removal", "$a")])
        .await?;

    let left = stored(&fixture, "$a").await?;
    assert!(left.redacted);
    assert!(!left.raw.json().get().contains("my words"));
    assert!(!stored(&fixture, "$b").await?.redacted);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_reaching_the_store_after_its_redaction_leaves_no_words_there() -> TestResult {
    let fixture = Fixture::new("redaction-first").await?;
    fixture
        .joined(ROOM, vec![redaction("$removal", "$late")])
        .await?;

    fixture
        .joined(ROOM, vec![text("$late", "my words")])
        .await?;

    let left = stored(&fixture, "$late").await?;
    assert!(left.redacted);
    assert!(!left.raw.json().get().contains("my words"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_state_event_keeps_what_the_rules_of_redaction_keep() -> TestResult {
    let fixture = Fixture::new("redaction-keeps-membership").await?;
    let content = json!({ "membership": "join", "displayname": "Secret Name" });
    let mut member = event(BOB, "$member", "m.room.member", content);
    member["state_key"] = json!(BOB);
    fixture.joined(ROOM, vec![member]).await?;

    fixture
        .joined(ROOM, vec![redaction("$removal", "$member")])
        .await?;

    let left = stored(&fixture, "$member").await?;
    let left = left.raw.json().get();
    assert!(left.contains("membership"), "{left}");
    assert!(!left.contains("Secret Name"), "{left}");
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_outside_canonical_json_loses_its_words_all_the_same() -> TestResult {
    let fixture = Fixture::new("redaction-of-a-float").await?;
    let content = json!({ "msgtype": "m.text", "body": "my words", "weight": 1.5 });
    let message = event(BOB, "$odd", "m.room.message", content);
    fixture.joined(ROOM, vec![message]).await?;

    fixture
        .joined(ROOM, vec![redaction("$removal", "$odd")])
        .await?;

    let left = stored(&fixture, "$odd").await?;
    assert!(left.redacted);
    assert!(!left.raw.json().get().contains("my words"));
    assert!(left.raw.json().get().contains("$odd"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_batch_of_nothing_but_known_events_still_brings_a_redaction() -> TestResult {
    let fixture = with_decrypted_secret("known-batch").await?;
    let before = timeline(&fixture).await?;
    fixture
        .sync_room(ROOM, update(vec![text("$a", "one"), secret_copy()]))
        .await?;
    assert_secret_gone(&fixture).await?;
    assert_eq!(timeline(&fixture).await?, before);
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    assert_eq!(fixture.counts(ROOM)?, (2, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_batch_of_old_and_new_events_brings_a_redaction() -> TestResult {
    let fixture = with_decrypted_secret("mixed-batch").await?;
    fixture
        .sync_room(ROOM, update(vec![secret_copy(), text("$b", "two")]))
        .await?;
    assert_secret_gone(&fixture).await?;
    assert_eq!(timeline(&fixture).await?, ["$a", "$secret", "$b"]);
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("two"));
    assert_eq!(fixture.counts(ROOM)?, (3, 0));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nothing_of_a_redacted_event_comes_back_after_a_restart() -> TestResult {
    let fixture = with_decrypted_secret("restart").await?;
    fixture.sync_room(ROOM, update(vec![secret_copy()])).await?;
    let fixture = fixture.reopened().await?;
    assert_secret_gone(&fixture).await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    Ok(())
}

/// A replayed response or a slow page of history has the event as it was.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_earlier_copy_does_not_undo_a_redaction() -> TestResult {
    let fixture = with_decrypted_secret("older-copy").await?;
    fixture.sync_room(ROOM, update(vec![secret_copy()])).await?;
    fixture
        .sync_room(ROOM, update(vec![encrypted("$secret")]))
        .await?;
    assert_secret_gone(&fixture).await?;
    Ok(())
}

/// The copy has lost the relation, and without it the edit would read as a
/// message of its own, or the original keep showing what it said.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_edit_stays_known_as_an_edit_and_stops_counting() -> TestResult {
    let fixture = Fixture::new("redacted-edit").await?;
    fixture
        .joined(
            ROOM,
            vec![text("$a", "one"), edit_by(BOB, "$edit", "$a", "uno")],
        )
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("uno"));
    fixture
        .sync_room(
            ROOM,
            update(vec![redacted_copy(BOB, "$edit", "m.room.message")]),
        )
        .await?;
    let edit = stored(&fixture, "$edit").await?;
    assert_eq!(edit.relates_to.as_ref().map(|id| id.as_str()), Some("$a"));
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_thread_reply_stays_out_of_the_main_timeline() -> TestResult {
    let fixture = Fixture::new("redacted-reply").await?;
    fixture
        .joined(
            ROOM,
            vec![
                text("$root", "root"),
                super::in_thread("$reply", "$root", "reply"),
            ],
        )
        .await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![redacted_copy(BOB, "$reply", "m.room.message")]),
        )
        .await?;
    let reply = stored(&fixture, "$reply").await?;
    assert_eq!(
        reply.thread_root.as_ref().map(|id| id.as_str()),
        Some("$root")
    );
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("root"));
    Ok(())
}
