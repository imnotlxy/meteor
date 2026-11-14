//! Reactions to the user's messages in a row's preview.

use super::{
    BOB, Fixture, ME, ROOM, TestResult, edit_by, encrypted_relation, event, reaction_by,
    redacted_copy, redaction, text, text_by, update,
};
use serde_json::{Value, json};
use std::collections::BTreeSet;

const CAROL: &str = "@carol:localhost";

fn at(mut event: Value, ts: u64) -> Value {
    event["origin_server_ts"] = json!(ts);
    event
}

fn mine(id: &str, body: &str) -> Value {
    text_by(ME, id, body)
}

/// The user said something, and Bob answered.
async fn answered(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture
        .joined(ROOM, vec![mine("$mine", "hello"), text("$answer", "hi")])
        .await?;
    Ok(fixture)
}

fn shown(fixture: &Fixture) -> Result<Value, Box<dyn std::error::Error>> {
    Ok(fixture.row(ROOM)?["lastMessage"].clone())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_to_an_own_message_shows_over_the_latest_message() -> TestResult {
    let fixture = answered("shown").await?;
    let counts = fixture.counts(ROOM)?;
    fixture
        .sync_room(
            ROOM,
            update(vec![at(reaction_by(BOB, "$r", "$mine", "👍"), 200)]),
        )
        .await?;
    let brief = shown(&fixture)?;
    assert_eq!(brief["eventId"], json!("$r"));
    assert_eq!(brief["senderId"], json!(BOB));
    assert_eq!(brief["isOwnMessage"], json!(false));
    assert_eq!(brief["timestampMillis"], json!(200));
    assert_eq!(
        brief["preview"],
        json!({
            "type": "reaction",
            "key": "👍",
            "message": { "type": "text", "body": "hello" },
        })
    );
    assert_eq!(brief["covered"]["eventId"], json!("$answer"));
    assert_eq!(brief["covered"]["timestampMillis"], json!(100));
    assert_eq!(fixture.counts(ROOM)?, counts);
    let fixture = fixture.reopened().await?;
    assert_eq!(shown(&fixture)?["eventId"], json!("$r"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_to_a_message_of_someone_else_does_not_show() -> TestResult {
    let fixture = answered("others-message").await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![reaction_by(CAROL, "$r", "$answer", "👍")]),
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$answer"));
    assert_eq!(shown(&fixture)?.get("covered"), None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_own_reaction_does_not_show() -> TestResult {
    let fixture = answered("own-reaction").await?;
    fixture
        .sync_room(ROOM, update(vec![reaction_by(ME, "$r", "$mine", "👍")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$answer"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_newer_message_takes_the_preview_back() -> TestResult {
    let fixture = answered("covered").await?;
    fixture
        .sync_room(ROOM, update(vec![reaction_by(BOB, "$r", "$mine", "👍")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r"));
    fixture
        .sync_room(ROOM, update(vec![text("$later", "anyway")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$later"));
    assert_eq!(shown(&fixture)?.get("covered"), None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_newest_of_the_reactions_shows() -> TestResult {
    let fixture = answered("newest").await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![
                reaction_by(BOB, "$r1", "$mine", "👍"),
                reaction_by(CAROL, "$r2", "$mine", "🎉"),
                reaction_by(CAROL, "$other", "$answer", "👀"),
            ]),
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r2"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_taken_back_leaves_the_preview_as_if_it_never_was() -> TestResult {
    let fixture = answered("taken-back").await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![
                reaction_by(BOB, "$r1", "$mine", "👍"),
                reaction_by(CAROL, "$r2", "$mine", "🎉"),
            ]),
        )
        .await?;
    fixture
        .sync_room(ROOM, update(vec![redaction("$x2", "$r2")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r1"));
    fixture
        .sync_room(ROOM, update(vec![redaction("$x1", "$r1")]))
        .await?;
    let brief = shown(&fixture)?;
    assert_eq!(brief["eventId"], json!("$answer"));
    assert_eq!(brief["preview"]["type"], json!("text"));
    assert_eq!(brief.get("covered"), None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_that_arrives_redacted_does_not_show() -> TestResult {
    let fixture = answered("redacted-copy").await?;
    fixture
        .sync_room(ROOM, update(vec![redacted_copy(BOB, "$r", "m.reaction")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$answer"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_to_a_message_taken_back_does_not_show() -> TestResult {
    let fixture = answered("target-redacted").await?;
    fixture
        .sync_room(ROOM, update(vec![reaction_by(BOB, "$r", "$mine", "👍")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r"));
    fixture
        .sync_room(ROOM, update(vec![redaction("$x", "$mine")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$answer"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_to_a_message_in_a_thread_does_not_show() -> TestResult {
    let fixture = answered("thread").await?;
    let reply = event(
        ME,
        "$reply",
        "m.room.message",
        json!({
            "msgtype": "m.text",
            "body": "in the thread",
            "m.relates_to": { "rel_type": "m.thread", "event_id": "$answer" },
        }),
    );
    fixture
        .sync_room(
            ROOM,
            update(vec![reply, reaction_by(BOB, "$r", "$reply", "👍")]),
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$answer"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_of_an_ignored_user_does_not_show() -> TestResult {
    let fixture = answered("ignored").await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![
                reaction_by(BOB, "$r1", "$mine", "👍"),
                reaction_by(CAROL, "$r2", "$mine", "🎉"),
            ]),
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r2"));
    fixture
        .global_data(
            "m.ignored_user_list",
            json!({ "ignored_users": { CAROL: {} } }),
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r1"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_reaction_shows_once_it_is_decrypted() -> TestResult {
    let fixture = answered("encrypted").await?;
    let counts = fixture.counts(ROOM)?;
    fixture
        .sync_room(
            ROOM,
            update(vec![encrypted_relation("$r", "m.annotation", "$mine")]),
        )
        .await?;
    fixture.model.refresh(BTreeSet::new()).await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$answer"));
    assert_eq!(fixture.counts(ROOM)?, counts);
    fixture
        .decrypt(
            ROOM,
            "$r",
            "m.reaction",
            json!({ "m.relates_to": {
                "rel_type": "m.annotation", "event_id": "$mine", "key": "👍",
            } }),
        )
        .await?;
    let brief = shown(&fixture)?;
    assert_eq!(brief["eventId"], json!("$r"));
    assert_eq!(brief["preview"]["key"], json!("👍"));
    assert_eq!(brief["covered"]["eventId"], json!("$answer"));
    assert_eq!(fixture.counts(ROOM)?, counts);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_reacted_message_reads_as_its_latest_edit() -> TestResult {
    let fixture = answered("edited").await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![
                reaction_by(BOB, "$r", "$mine", "👍"),
                edit_by(ME, "$edit", "$mine", "hello there"),
            ]),
        )
        .await?;
    let brief = shown(&fixture)?;
    assert_eq!(brief["eventId"], json!("$r"));
    assert_eq!(brief["preview"]["message"]["body"], json!("hello there"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_to_media_names_the_kind_of_message() -> TestResult {
    let fixture = Fixture::new("media").await?;
    let voice = event(
        ME,
        "$voice",
        "m.room.message",
        json!({
            "msgtype": "m.audio",
            "body": "voice.ogg",
            "url": "mxc://localhost/voice",
            "org.matrix.msc3245.voice": {},
        }),
    );
    fixture
        .joined(ROOM, vec![voice, reaction_by(BOB, "$r", "$voice", "👍")])
        .await?;
    let brief = shown(&fixture)?;
    assert_eq!(
        brief["preview"]["message"],
        json!({ "type": "voiceMessage" })
    );
    assert_eq!(brief["covered"]["eventId"], json!("$voice"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_custom_image_reaction_carries_its_shortcode() -> TestResult {
    let fixture = answered("image").await?;
    let mut reaction = reaction_by(BOB, "$r", "$mine", "mxc://localhost/party");
    reaction["content"]["com.beeper.reaction.shortcode"] = json!(":party:");
    fixture.sync_room(ROOM, update(vec![reaction])).await?;
    let preview = shown(&fixture)?["preview"].clone();
    assert_eq!(preview["key"], json!("mxc://localhost/party"));
    assert_eq!(preview["shortcode"], json!(":party:"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_without_a_key_does_not_show() -> TestResult {
    let fixture = answered("keyless").await?;
    fixture
        .sync_room(ROOM, update(vec![reaction_by(BOB, "$r", "$mine", "")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$answer"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reaction_without_a_key_leaves_the_one_before_it_showing() -> TestResult {
    let fixture = answered("keyless-over-older").await?;
    fixture
        .sync_room(
            ROOM,
            update(vec![
                reaction_by(BOB, "$r1", "$mine", "👍"),
                reaction_by(BOB, "$r2", "$mine", ""),
            ]),
        )
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$r1"));
    Ok(())
}
