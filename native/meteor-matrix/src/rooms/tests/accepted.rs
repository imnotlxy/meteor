//! What an answer of sync does to a write it may not know.

use super::{BOB, Fixture, ME, ROOM, TestResult, member, room_id, text};
use crate::rooms::{TagWrite, Tags};
use ruma::{
    event_id,
    events::{RoomAccountDataEventType, StateEventType, room::member::MembershipState},
    serde::Raw,
    user_id,
};
use serde_json::{Map, Value, json};

const OTHER: &str = "!other:localhost";

async fn with_a_room(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    fixture.joined(OTHER, vec![text("$b", "two")]).await?;
    fixture.model.sync_request_leaves();
    Ok(fixture)
}

async fn tag_names(
    fixture: &Fixture,
    room: &str,
) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    let tags: Tags = fixture.model.tags_of(room_id(room)).await?;
    Ok(tags.keys().cloned().collect())
}

fn folder_leaves(fixture: &Fixture, name: &str) -> TagWrite {
    let tag = Some(Map::new());
    fixture
        .model
        .tag_write_leaves(&room_id(ROOM), name.to_owned(), tag)
}

fn removal_leaves(fixture: &Fixture, name: &str) -> TagWrite {
    fixture
        .model
        .tag_write_leaves(&room_id(ROOM), name.to_owned(), None)
}

async fn accept_folder(fixture: &Fixture, name: &str) -> TestResult {
    let write = folder_leaves(fixture, name);
    fixture.model.accept_tag(write).await?;
    Ok(())
}

async fn accept_removal(fixture: &Fixture, name: &str) -> TestResult {
    let write = removal_leaves(fixture, name);
    fixture.model.accept_tag(write).await?;
    Ok(())
}

fn tags(tags: Value) -> Value {
    json!({ "tags": tags })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_older_than_a_tag_does_not_take_it_back() -> TestResult {
    let fixture = with_a_room("older-answer-keeps-tag").await?;
    accept_folder(&fixture, "u.Work").await?;

    fixture.room_data(ROOM, "m.tag", tags(json!({}))).await?;

    assert_eq!(tag_names(&fixture, ROOM).await?, ["u.Work"]);
    assert_eq!(fixture.row(ROOM)?["folders"], json!(["Work"]));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_answer_still_brings_what_another_device_tagged() -> TestResult {
    let fixture = with_a_room("older-answer-merges").await?;
    accept_folder(&fixture, "u.Work").await?;

    let theirs = tags(json!({ "m.favourite": { "order": 0.25 } }));
    fixture.room_data(ROOM, "m.tag", theirs).await?;

    assert_eq!(tag_names(&fixture, ROOM).await?, ["m.favourite", "u.Work"]);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_older_than_a_removal_does_not_bring_the_tag_back() -> TestResult {
    let fixture = with_a_room("older-answer-keeps-removal").await?;
    let before = tags(json!({ "u.Work": {} }));
    fixture.room_data(ROOM, "m.tag", before.clone()).await?;
    fixture.model.sync_request_leaves();
    accept_removal(&fixture, "u.Work").await?;

    fixture.room_data(ROOM, "m.tag", before).await?;

    assert!(tag_names(&fixture, ROOM).await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn writes_come_back_in_the_order_the_server_took_them() -> TestResult {
    let fixture = with_a_room("older-answer-order").await?;
    accept_folder(&fixture, "u.Work").await?;
    accept_removal(&fixture, "u.Work").await?;

    fixture.room_data(ROOM, "m.tag", tags(json!({}))).await?;

    assert!(tag_names(&fixture, ROOM).await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_answer_for_another_room_gets_none_of_the_tag() -> TestResult {
    let fixture = with_a_room("older-answer-other-room").await?;
    accept_folder(&fixture, "u.Work").await?;

    fixture.room_data(OTHER, "m.tag", tags(json!({}))).await?;

    assert!(tag_names(&fixture, OTHER).await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_older_than_a_mark_does_not_take_it_back() -> TestResult {
    let fixture = with_a_room("older-answer-keeps-mark").await?;
    let event = json!({ "type": "m.marked_unread", "content": { "unread": true } });
    let raw = Raw::from_json_string(event.to_string())?;
    let event_type = RoomAccountDataEventType::from("m.marked_unread");
    fixture
        .model
        .accept_room_account_data(&room_id(ROOM), event_type, raw)
        .await?;

    let older = json!({ "unread": false });
    fixture.room_data(ROOM, "m.marked_unread", older).await?;

    assert_eq!(fixture.row(ROOM)?["isMarkedUnread"], json!(true));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_to_a_later_request_has_the_last_word() -> TestResult {
    let fixture = with_a_room("later-answer-wins").await?;
    accept_folder(&fixture, "u.Work").await?;

    fixture.model.sync_request_leaves();
    fixture.room_data(ROOM, "m.tag", tags(json!({}))).await?;

    assert!(tag_names(&fixture, ROOM).await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_removal_by_another_device_after_the_tag_came_back_stands() -> TestResult {
    let fixture = with_a_room("removal-after-tag-came-back").await?;
    let write = folder_leaves(&fixture, "u.Work");
    fixture
        .room_data(ROOM, "m.tag", tags(json!({ "u.Work": {} })))
        .await?;
    fixture.model.sync_request_leaves();
    fixture.model.accept_tag(write).await?;

    fixture.room_data(ROOM, "m.tag", tags(json!({}))).await?;

    assert!(tag_names(&fixture, ROOM).await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_removal_stored_before_the_server_took_the_tag_stands() -> TestResult {
    let fixture = with_a_room("removal-before-tag-taken").await?;
    let write = folder_leaves(&fixture, "u.Work");
    fixture
        .room_data(ROOM, "m.tag", tags(json!({ "u.Work": {} })))
        .await?;
    fixture.model.sync_request_leaves();
    fixture.room_data(ROOM, "m.tag", tags(json!({}))).await?;

    fixture.model.accept_tag(write).await?;

    assert!(tag_names(&fixture, ROOM).await?.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_tag_another_device_put_back_after_a_removal_came_back_stands() -> TestResult {
    let fixture = with_a_room("tag-after-removal-came-back").await?;
    let theirs = tags(json!({ "u.Work": {} }));
    fixture.room_data(ROOM, "m.tag", theirs.clone()).await?;
    fixture.model.sync_request_leaves();
    let write = removal_leaves(&fixture, "u.Work");
    fixture.room_data(ROOM, "m.tag", tags(json!({}))).await?;
    fixture.model.sync_request_leaves();
    fixture.model.accept_tag(write).await?;

    fixture.room_data(ROOM, "m.tag", theirs).await?;

    assert_eq!(tag_names(&fixture, ROOM).await?, ["u.Work"]);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_of_another_tag_does_not_tell_a_write_came_back() -> TestResult {
    let fixture = with_a_room("other-tag-not-came-back").await?;
    let write = folder_leaves(&fixture, "u.Work");
    let theirs = tags(json!({ "m.favourite": {} }));
    fixture.room_data(ROOM, "m.tag", theirs.clone()).await?;
    fixture.model.accept_tag(write).await?;

    fixture.room_data(ROOM, "m.tag", theirs).await?;

    assert_eq!(tag_names(&fixture, ROOM).await?, ["m.favourite", "u.Work"]);
    Ok(())
}

fn levels(id: &str, bob: i64) -> Value {
    json!({
        "type": "m.room.power_levels",
        "state_key": "",
        "content": { "users": { ME: 100, BOB: bob } },
        "sender": ME,
        "event_id": id,
        "origin_server_ts": 1,
    })
}

fn state_answer(state: Value) -> Value {
    json!({ "required_state": [state], "timeline": [] })
}

async fn level_of_bob(fixture: &Fixture) -> Result<i64, Box<dyn std::error::Error>> {
    let bob = fixture
        .model
        .member_row(&room_id(ROOM), user_id!("@bob:localhost"))
        .await?;
    Ok(bob.ok_or("no Bob")?.power)
}

/// With Bob at level 0 from `$old`, the server took level 50 as `$sent`.
async fn with_a_sent_level(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = with_a_room(name).await?;
    fixture
        .sync_room(ROOM, state_answer(levels("$old", 0)))
        .await?;
    fixture.model.sync_request_leaves();
    let room = room_id(ROOM);
    let event_type = StateEventType::RoomPowerLevels;
    let asked = fixture.model.state_asked(&room, event_type, "").await?;
    let content = json!({ "users": { ME: 100, BOB: 50 } });
    let raw = asked.sent_event(event_id!("$sent"), user_id!("@me:localhost"), &content)?;
    fixture
        .model
        .accept_sent_state(&room, asked, event_id!("$sent").to_owned(), raw)
        .await?;
    Ok(fixture)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_with_the_state_a_write_replaced_does_not_take_it_back() -> TestResult {
    let fixture = with_a_sent_level("older-answer-keeps-state").await?;

    fixture
        .sync_room(ROOM, state_answer(levels("$old", 0)))
        .await?;

    assert_eq!(level_of_bob(&fixture).await?, 50);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_with_state_newer_than_a_write_stands() -> TestResult {
    let fixture = with_a_sent_level("newer-state-stands").await?;

    fixture
        .sync_room(ROOM, state_answer(levels("$newer", 25)))
        .await?;

    assert_eq!(level_of_bob(&fixture).await?, 25);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn state_put_back_by_a_later_request_stands() -> TestResult {
    let fixture = with_a_sent_level("later-state-wins").await?;

    fixture.model.sync_request_leaves();
    fixture
        .sync_room(ROOM, state_answer(levels("$old", 0)))
        .await?;

    assert_eq!(level_of_bob(&fixture).await?, 0);
    Ok(())
}

fn invite() -> Value {
    let invited = json!({
        "type": "m.room.member",
        "state_key": ME,
        "sender": BOB,
        "content": { "membership": "invite" },
    });
    json!({ "initial": true, "invite_state": [invited] })
}

async fn membership(fixture: &Fixture) -> Result<MembershipState, Box<dyn std::error::Error>> {
    let found = fixture.model.membership(room_id(ROOM)).await?;
    Ok(found.ok_or("no room")?)
}

/// The server took the join of a room the user was invited to.
async fn with_an_accepted_invite(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture.sync_room(ROOM, invite()).await?;
    fixture.model.sync_request_leaves();
    fixture.model.mark_joined(&room_id(ROOM)).await?;
    Ok(fixture)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_older_than_a_join_leaves_the_user_in() -> TestResult {
    let fixture = with_an_accepted_invite("older-answer-keeps-join").await?;

    let outcome = fixture.sync_room(ROOM, invite()).await?;

    assert_eq!(membership(&fixture).await?, MembershipState::Join);
    assert!(outcome.membership_changes.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn being_removed_right_after_joining_stands() -> TestResult {
    let fixture = with_an_accepted_invite("removal-after-join-stands").await?;
    let removal = json!({ "required_state": [member(ME, "leave", None)] });

    let outcome = fixture.sync_room(ROOM, removal).await?;

    assert_eq!(membership(&fixture).await?, MembershipState::Leave);
    assert!(!outcome.membership_changes.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_from_a_later_request_stands() -> TestResult {
    let fixture = with_an_accepted_invite("later-invite-stands").await?;

    fixture.model.sync_request_leaves();
    fixture.sync_room(ROOM, invite()).await?;

    assert_eq!(membership(&fixture).await?, MembershipState::Invite);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_older_than_leaving_does_not_bring_the_room_back() -> TestResult {
    let fixture = with_a_room("older-answer-keeps-leave").await?;
    fixture.model.mark_left(&room_id(ROOM)).await?;

    let older = json!({ "required_state": [member(ME, "join", None)], "timeline": [] });
    let outcome = fixture.sync_room(ROOM, older).await?;

    assert_eq!(membership(&fixture).await?, MembershipState::Leave);
    assert!(outcome.membership_changes.is_empty());
    assert!(fixture.try_row(ROOM)?.is_none());
    Ok(())
}
