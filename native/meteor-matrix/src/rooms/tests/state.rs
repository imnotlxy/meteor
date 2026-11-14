//! What a response may say about state, and what its silence means.

use super::{
    BOB, Fixture, ME, ROOM, TestResult, joined_room, member, room_id, state_event, text, update,
};
use meteor_store::StoredEvent;
use ruma::events::room::member::MembershipState;
use serde_json::{Value, json};

fn named(name: &str) -> Value {
    let mut entry = joined_room(Vec::new());
    if let Some(state) = entry["required_state"].as_array_mut() {
        state.push(state_event("m.room.name", "", json!({ "name": name })));
        state.push(state_event(
            "m.room.avatar",
            "",
            json!({ "url": "mxc://localhost/avatar" }),
        ));
        state.push(state_event(
            "m.room.encryption",
            "",
            json!({ "algorithm": "m.megolm.v1.aes-sha2" }),
        ));
    }
    entry
}

async fn named_room(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture.sync_room(ROOM, named("Old name")).await?;
    Ok(fixture)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_complete_answer_without_the_name_clears_it() -> TestResult {
    let fixture = named_room("whole-clears").await?;
    fixture.sync_room(ROOM, joined_room(Vec::new())).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["name"], json!("Bob"));
    assert_eq!(row["avatarUrl"], Value::Null);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_update_without_the_name_leaves_it() -> TestResult {
    let fixture = named_room("changes-keep").await?;
    fixture
        .sync_room(ROOM, update(vec![text("$a", "one")]))
        .await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["name"], json!("Old name"));
    assert_eq!(row["avatarUrl"], json!("mxc://localhost/avatar"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn silence_on_encryption_never_turns_it_off() -> TestResult {
    let fixture = named_room("encryption-sticky").await?;
    fixture.sync_room(ROOM, joined_room(Vec::new())).await?;
    assert_eq!(fixture.row(ROOM)?["isEncrypted"], json!(true));
    let room = room_id(ROOM);
    let settings = fixture
        .store
        .read(move |tx| tx.state_event(&room, &ruma::events::StateEventType::RoomEncryption, ""))
        .await?;
    assert!(settings.is_some());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn new_power_levels_reach_the_members_stored_earlier() -> TestResult {
    let fixture = Fixture::new("member-power").await?;
    fixture.joined(ROOM, Vec::new()).await?;
    let levels = state_event("m.room.power_levels", "", json!({ "users": { BOB: 50 } }));
    fixture
        .sync_room(ROOM, json!({ "required_state": [levels] }))
        .await?;
    let room = room_id(ROOM);
    let bob = ruma::UserId::parse(BOB)?;
    let member = fixture.store.read(move |tx| tx.member(&room, &bob)).await?;
    assert_eq!(member.map(|member| member.power), Some(50));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_name_coming_back_replaces_the_absence() -> TestResult {
    let fixture = named_room("name-returns").await?;
    fixture.sync_room(ROOM, joined_room(Vec::new())).await?;
    fixture
        .sync_room(
            ROOM,
            json!({ "required_state": [state_event("m.room.name", "", json!({ "name": "New" }))] }),
        )
        .await?;
    assert_eq!(fixture.row(ROOM)?["name"], json!("New"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_absence_survives_a_restart() -> TestResult {
    let fixture = named_room("absence-restart").await?;
    fixture.sync_room(ROOM, joined_room(Vec::new())).await?;
    let fixture = fixture.reopened().await?;
    assert_eq!(fixture.row(ROOM)?["name"], json!("Bob"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn silence_on_members_removes_none() -> TestResult {
    let fixture = named_room("members-stay").await?;
    let entry = json!({
        "initial": true,
        "required_state": [state_event("m.room.name", "", json!({ "name": "Old name" }))],
    });
    fixture.sync_room(ROOM, entry).await?;
    assert_eq!(
        fixture.model.membership(room_id(ROOM)).await?,
        Some(MembershipState::Join)
    );
    let room = room_id(ROOM);
    let bob = fixture
        .store
        .read(move |tx| tx.state_event(&room, &ruma::events::StateEventType::RoomMember, BOB))
        .await?;
    assert!(bob.is_some());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn own_membership_follows_the_own_member_event() -> TestResult {
    let fixture = Fixture::new("own-membership").await?;
    let entry = json!({
        "initial": true,
        "required_state": [member(ME, "knock", None)],
    });
    let outcome = fixture.sync_room(ROOM, entry).await?;
    assert_eq!(outcome.membership_changes.len(), 1);
    assert_eq!(
        fixture.model.membership(room_id(ROOM)).await?,
        Some(MembershipState::Knock)
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_knock_seen_through_stripped_state_stays_a_knock() -> TestResult {
    let fixture = Fixture::new("stripped-knock").await?;
    let entry = json!({
        "initial": true,
        "invite_state": [{
            "type": "m.room.member",
            "state_key": ME,
            "sender": ME,
            "content": { "membership": "knock" },
        }],
    });
    fixture.sync_room(ROOM, entry).await?;
    assert_eq!(
        fixture.model.membership(room_id(ROOM)).await?,
        Some(MembershipState::Knock)
    );
    assert_eq!(fixture.try_row(ROOM)?, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn members_of_encrypted_rooms_are_tracked() -> TestResult {
    let fixture = Fixture::new("tracked").await?;
    let outcome = fixture.sync_room(ROOM, named("Name")).await?;
    assert!(outcome.newly_encrypted.contains(&room_id(ROOM)));
    assert_eq!(outcome.tracked_users.len(), 2);
    let later = fixture
        .sync_room(
            ROOM,
            json!({ "required_state": [member("@carol:localhost", "join", None)] }),
        )
        .await?;
    assert!(later.newly_encrypted.is_empty());
    assert_eq!(later.tracked_users.len(), 1);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn members_of_plain_rooms_are_not_tracked() -> TestResult {
    let fixture = Fixture::new("untracked").await?;
    let outcome = fixture.sync_room(ROOM, joined_room(Vec::new())).await?;
    assert!(outcome.tracked_users.is_empty());
    Ok(())
}

async fn timeline_events(
    fixture: &Fixture,
) -> Result<Vec<StoredEvent>, Box<dyn std::error::Error>> {
    let room = room_id(ROOM);
    let events = fixture
        .store
        .read(move |tx| {
            ["$a", "$b"]
                .into_iter()
                .filter_map(|id| ruma::EventId::parse(id).ok())
                .map(|id| tx.event(&room, &id))
                .collect::<Result<Vec<_>, _>>()
        })
        .await?;
    Ok(events.into_iter().flatten().collect())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_event_is_stored_once_however_often_it_comes() -> TestResult {
    let fixture = Fixture::new("dedupe").await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), text("$b", "two")])
        .await?;
    fixture
        .sync_room(ROOM, update(vec![text("$b", "two")]))
        .await?;
    assert_eq!(timeline_events(&fixture).await?.len(), 2);
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$b"));
    assert_eq!(fixture.counts(ROOM)?.0, 2);
    Ok(())
}

/// One bad room must not stop the response, and with it the whole account,
/// from being stored: the response would come back the same way forever
/// (CVE-2025-66622).
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_of_malformed_stripped_state_does_not_hold_up_the_others() -> TestResult {
    let fixture = Fixture::new("malformed-invite").await?;
    let bad_invite = json!({
        "initial": true,
        "invite_state": [
            { "type": "m.room.member", "state_key": ME, "content": "not an object" },
            { "type": "m.room.name", "state_key": 7, "sender": 7, "content": { "name": 7 } },
            { "state_key": "", "content": {} },
            "not an event",
        ],
    });
    fixture
        .sync(json!({ "rooms": {
            "!bad:localhost": bad_invite,
            ROOM: joined_room(vec![text("$a", "one")]),
        } }))
        .await?;
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    assert_eq!(
        fixture.model.membership(room_id("!bad:localhost")).await?,
        Some(MembershipState::Invite)
    );
    Ok(())
}

/// Power levels past what a room version allows must not get in the way of
/// working out the room (CVE-2025-59047).
#[tokio::test(crate = "crate::testing::scoped")]
async fn power_levels_out_of_range_leave_the_room_working() -> TestResult {
    let fixture = Fixture::new("wild-power-levels").await?;
    let mut entry = joined_room(Vec::new());
    entry["required_state"]
        .as_array_mut()
        .ok_or("no state")?
        .push(state_event(
            "m.room.power_levels",
            "",
            json!({
                "users_default": 9_007_199_254_740_993_u64,
                "users": { BOB: "a lot", ME: -9_007_199_254_740_993_i64 },
                "notifications": "none",
            }),
        ));
    fixture.sync_room(ROOM, entry).await?;
    fixture
        .sync_room(ROOM, update(vec![text("$a", "one")]))
        .await?;
    assert_eq!(fixture.counts(ROOM)?, (1, 0));
    assert_eq!(fixture.preview_body(ROOM)?.as_deref(), Some("one"));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_event_coming_again_stays_where_it_was() -> TestResult {
    let fixture = Fixture::new("repeated-older").await?;
    fixture
        .joined(ROOM, vec![text("$a", "one"), text("$b", "two")])
        .await?;
    fixture
        .sync_room(ROOM, update(vec![text("$a", "one")]))
        .await?;
    assert_eq!(fixture.preview_event(ROOM)?.as_deref(), Some("$b"));
    Ok(())
}
