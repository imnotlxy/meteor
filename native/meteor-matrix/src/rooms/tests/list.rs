//! What a row says about the room itself, and which changes make a new
//! revision.

use super::{
    BOB, Fixture, ME, ROOM, TestResult, joined_room, member, next_change, room_id, state_event,
    text, update,
};
use crate::rooms::{
    CHANGE_BACKLOG, MarkRequests, MarkWrite, RoomListDelta, UnreadMarkWrites, mark_requests,
};
use serde_json::json;
use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex},
};
use tokio::sync::Notify;

#[tokio::test(crate = "crate::testing::scoped")]
async fn summaries_carry_the_unread_mark_in_camel_case() -> TestResult {
    let fixture = Fixture::new("camel-case").await?;
    fixture.joined(ROOM, Vec::new()).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["isMarkedUnread"], json!(false));
    assert!(row.get("is_marked_unread").is_none());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_room_has_a_row_and_an_update_touches_only_its_own() -> TestResult {
    let fixture = Fixture::new("revisions").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    fixture
        .joined("!other:localhost", vec![text("$b", "two")])
        .await?;
    let before = fixture.model.snapshot();
    let mut changes = fixture.model.subscribe();
    fixture
        .sync_room(ROOM, update(vec![text("$c", "three")]))
        .await?;
    let change = next_change(&mut changes).await?;
    assert_eq!(change.changed, [room_id(ROOM)]);
    let after = fixture.model.snapshot();
    assert_eq!(after.revision, change.revision);
    assert!(after.revision > before.revision);
    let revision_of = |snapshot: &crate::rooms::RoomListSnapshot, room: &str| {
        snapshot
            .rows
            .iter()
            .find(|row| row.room_id == room)
            .map(|row| row.revision)
    };
    assert_eq!(
        revision_of(&after, "!other:localhost"),
        revision_of(&before, "!other:localhost")
    );
    Ok(())
}

/// The app keeps the rows it decoded by their revision alone.
#[tokio::test(crate = "crate::testing::scoped")]
async fn rows_that_change_together_each_have_a_revision_of_their_own() -> TestResult {
    let fixture = Fixture::new("own-revisions").await?;
    let mut changes = fixture.model.subscribe();
    fixture
        .sync(json!({ "rooms": {
            ROOM: joined_room(vec![text("$a", "one")]),
            "!other:localhost": joined_room(vec![text("$b", "two")]),
        } }))
        .await?;
    let change = next_change(&mut changes).await?;
    assert_eq!(change.changed.len(), 2);
    let snapshot = fixture.model.snapshot();
    let revisions: BTreeSet<_> = snapshot.rows.iter().map(|row| row.revision).collect();
    assert_eq!(revisions.len(), 2);
    assert!(!revisions.contains(&snapshot.revision));
    Ok(())
}

/// The app reads only the rows that changed since the revision it holds.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reader_learns_which_rows_changed_and_which_left_since_its_revision() -> TestResult {
    let fixture = Fixture::new("read-since").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    fixture
        .joined("!other:localhost", vec![text("$b", "two")])
        .await?;
    let held = fixture.model.snapshot().revision;
    assert_eq!(
        fixture.model.read_since(held).since,
        Some(RoomListDelta::default())
    );

    fixture
        .sync_room("!other:localhost", update(vec![text("$c", "three")]))
        .await?;
    let read = fixture.model.read_since(held);
    let Some(other) = read
        .snapshot
        .rows
        .iter()
        .position(|row| row.room_id == "!other:localhost")
    else {
        panic!("the other room is listed");
    };
    let only_other = RoomListDelta {
        changed: vec![other as u32],
        removed: Vec::new(),
    };
    assert_eq!(read.since, Some(only_other.clone()));

    fixture
        .sync_room(
            ROOM,
            json!({ "required_state": [member(ME, "leave", None)] }),
        )
        .await?;
    let read = fixture.model.read_since(held);
    assert_eq!(read.snapshot.rows.len(), 1);
    assert_eq!(
        read.since,
        Some(RoomListDelta {
            changed: vec![0],
            removed: vec![room_id(ROOM)],
        })
    );
    Ok(())
}

/// A reader at a revision this list never had, or whose changes it no
/// longer keeps, may hold anything, so it reads the whole list.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_revision_the_list_does_not_know_reads_the_whole_list() -> TestResult {
    let fixture = Fixture::new("read-whole").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let held = fixture.model.snapshot().revision;
    assert_eq!(fixture.model.read_since(0).since, None);
    assert_eq!(fixture.model.read_since(held + 1_000_000).since, None);

    for n in 0..CHANGE_BACKLOG {
        let id = format!("$n{n}");
        fixture
            .sync_room(ROOM, update(vec![text(&id, &id)]))
            .await?;
    }
    assert!(fixture.model.read_since(held).since.is_some());

    fixture
        .sync_room(ROOM, update(vec![text("$last", "last")]))
        .await?;
    assert_eq!(fixture.model.read_since(held).since, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_response_that_changes_no_row_makes_no_revision() -> TestResult {
    let fixture = Fixture::new("no-revision").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let before = fixture.model.snapshot().revision;
    fixture
        .sync_room(ROOM, update(vec![text("$a", "one")]))
        .await?;
    assert_eq!(fixture.model.snapshot().revision, before);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn account_data_for_a_room_never_seen_makes_no_row() -> TestResult {
    let fixture = Fixture::new("extension-only").await?;
    fixture
        .room_data("!unknown:localhost", "m.tag", json!({ "tags": {} }))
        .await?;
    fixture
        .sync(
            json!({ "extensions": { "receipts": { "rooms": { "!unknown:localhost": {
            "type": "m.receipt",
            "content": { "$a": { "m.read": { ME: { "ts": 1 } } } },
        } } } } }),
        )
        .await?;
    assert!(fixture.model.snapshot().rows.is_empty());
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn tags_reach_the_row() -> TestResult {
    let fixture = Fixture::new("tags").await?;
    fixture.joined(ROOM, Vec::new()).await?;
    fixture
        .room_data(
            ROOM,
            "m.tag",
            json!({ "tags": { "m.favourite": { "order": 0.5 }, "u.work": {} } }),
        )
        .await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["isPinned"], json!(true));
    assert_eq!(row["favouriteOrder"], json!(0.5));
    assert_eq!(row["folders"], json!(["work"]));
    Ok(())
}

/// Another device moving a room between the favourites and the rooms of low
/// priority reaches the row, which the list sorts by, as a change of it.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_priority_changed_elsewhere_changes_the_row() -> TestResult {
    let fixture = Fixture::new("priority").await?;
    fixture.joined(ROOM, Vec::new()).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["isLowPriority"], json!(false));
    let mut changes = fixture.model.subscribe();

    fixture
        .room_data(ROOM, "m.tag", json!({ "tags": { "m.lowpriority": {} } }))
        .await?;
    assert_eq!(next_change(&mut changes).await?.changed, [room_id(ROOM)]);
    let row = fixture.row(ROOM)?;
    assert_eq!(row["isLowPriority"], json!(true));
    assert_eq!(row["isPinned"], json!(false));

    fixture
        .room_data(ROOM, "m.tag", json!({ "tags": { "m.favourite": {} } }))
        .await?;
    assert_eq!(next_change(&mut changes).await?.changed, [room_id(ROOM)]);
    let row = fixture.row(ROOM)?;
    assert_eq!(row["isLowPriority"], json!(false));
    assert_eq!(row["isPinned"], json!(true));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_direct_chat_names_its_partner_before_its_members_are_loaded() -> TestResult {
    let fixture = Fixture::new("direct").await?;
    let entry = json!({
        "initial": true,
        "required_state": [member(ME, "join", None)],
        "joined_count": 2,
        "heroes": [{ "user_id": BOB, "displayname": "Bob" }],
    });
    fixture.sync_room(ROOM, entry).await?;
    fixture
        .global_data("m.direct", json!({ BOB: [ROOM] }))
        .await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["isDirect"], json!(true));
    assert_eq!(row["directUserId"], json!(BOB));
    assert_eq!(row["name"], json!("Bob"));
    assert_eq!(
        row["directPartner"],
        json!({ "userId": BOB, "isPresent": true }),
        "the counts tell that Bob is still in the chat"
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_draft_shows_once_the_room_is_refreshed() -> TestResult {
    let fixture = Fixture::new("draft").await?;
    fixture.joined(ROOM, Vec::new()).await?;
    let room = room_id(ROOM);
    let written = room.clone();
    fixture
        .store
        .write_durable(move |tx| {
            tx.put_draft(&meteor_store::DraftRow {
                room_id: written,
                thread: None,
                kind: meteor_store::DraftKind::Message,
                body: b"half a thought".to_vec(),
            })
        })
        .await?;
    fixture.model.refresh(BTreeSet::from([room])).await?;
    assert_eq!(fixture.row(ROOM)?["draftPreview"], json!("half a thought"));
    Ok(())
}

fn successor(tombstoned: &str) -> serde_json::Value {
    let mut entry = joined_room(Vec::new());
    let state = entry["required_state"].as_array_mut();
    if let Some(state) = state {
        state.push(state_event(
            "m.room.tombstone",
            "",
            json!({ "body": "moved", "replacement_room": tombstoned }),
        ));
    }
    entry
}

fn upgraded_from(predecessor: &str) -> serde_json::Value {
    let mut entry = joined_room(Vec::new());
    if let Some(state) = entry["required_state"].as_array_mut() {
        let mut create = state_event(
            "m.room.create",
            "",
            json!({ "room_version": "11", "predecessor": { "room_id": predecessor } }),
        );
        create["sender"] = json!("@creator:old.example");
        state.push(create);
    }
    entry
}

const NEW_ROOM: &str = "!new:localhost";

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_tombstoned_room_links_to_its_successor_and_stays_listed() -> TestResult {
    let fixture = Fixture::new("tombstone").await?;
    fixture.sync_room(ROOM, successor(NEW_ROOM)).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["successor"]["roomId"], json!(NEW_ROOM));
    assert_eq!(row["isOutdatedVersion"], json!(false));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_without_upgrades_has_no_links() -> TestResult {
    let fixture = Fixture::new("no-upgrade").await?;
    fixture.joined(ROOM, Vec::new()).await?;
    let row = fixture.row(ROOM)?;
    assert_eq!(row["successor"], serde_json::Value::Null);
    assert_eq!(row["predecessor"], serde_json::Value::Null);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_successor_links_back_through_its_creator_server() -> TestResult {
    let fixture = Fixture::new("predecessor").await?;
    fixture.sync_room(NEW_ROOM, upgraded_from(ROOM)).await?;
    let row = fixture.row(NEW_ROOM)?;
    assert_eq!(row["predecessor"]["roomId"], json!(ROOM));
    assert_eq!(row["predecessor"]["via"], json!(["old.example"]));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn joining_the_successor_outdates_the_old_room() -> TestResult {
    let fixture = Fixture::new("outdated").await?;
    fixture.sync_room(ROOM, successor(NEW_ROOM)).await?;
    let outcome = fixture.sync_room(NEW_ROOM, upgraded_from(ROOM)).await?;
    assert!(outcome.changed_rooms.contains(&room_id(ROOM)));
    assert_eq!(fixture.row(ROOM)?["isOutdatedVersion"], json!(true));
    Ok(())
}

/// The new room need not say where it came from.
#[tokio::test(crate = "crate::testing::scoped")]
async fn joining_a_successor_that_does_not_link_back_outdates_the_old_room() -> TestResult {
    let fixture = Fixture::new("outdated-one-way").await?;
    fixture.sync_room(ROOM, successor(NEW_ROOM)).await?;
    let outcome = fixture.sync_room(NEW_ROOM, joined_room(Vec::new())).await?;
    assert!(outcome.changed_rooms.contains(&room_id(ROOM)));
    assert_eq!(fixture.row(ROOM)?["isOutdatedVersion"], json!(true));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_number_of_members_reaches_a_name_made_of_them() -> TestResult {
    let fixture = Fixture::new("name-by-count").await?;
    let entry = json!({
        "initial": true,
        "required_state": [member(ME, "join", Some("Me"))],
        "heroes": [{ "user_id": BOB, "displayname": "Bob" }],
        "joined_count": 2,
    });
    fixture.sync_room(ROOM, entry).await?;
    let two = fixture.row(ROOM)?["name"].clone();
    fixture
        .sync_room(ROOM, json!({ "joined_count": 9 }))
        .await?;
    assert_ne!(fixture.row(ROOM)?["name"], two);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_an_invite_to_the_successor_leaves_the_old_room_in_charge() -> TestResult {
    let fixture = Fixture::new("invited-successor").await?;
    fixture.sync_room(ROOM, successor(NEW_ROOM)).await?;
    fixture
        .sync_room(
            NEW_ROOM,
            json!({ "initial": true, "invite_state": [{
                "type": "m.room.member",
                "state_key": ME,
                "sender": BOB,
                "content": { "membership": "invite" },
            }] }),
        )
        .await?;
    assert_eq!(fixture.row(ROOM)?["isOutdatedVersion"], json!(false));
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn links_leading_in_a_circle_count_as_not_there() -> TestResult {
    let fixture = Fixture::new("circle").await?;
    fixture.sync_room(ROOM, successor(NEW_ROOM)).await?;
    fixture.sync_room(NEW_ROOM, successor(ROOM)).await?;
    assert_eq!(fixture.row(ROOM)?["successor"], serde_json::Value::Null);
    assert_eq!(fixture.row(NEW_ROOM)?["successor"], serde_json::Value::Null);
    assert_eq!(fixture.row(ROOM)?["isOutdatedVersion"], json!(false));
    Ok(())
}

const THIRD_ROOM: &str = "!third:localhost";

/// Three rooms in a row, the first leading to the last.
async fn upgraded_twice(name: &str) -> Result<Fixture, Box<dyn std::error::Error>> {
    let fixture = Fixture::new(name).await?;
    fixture.sync_room(ROOM, successor(NEW_ROOM)).await?;
    fixture.sync_room(NEW_ROOM, successor(THIRD_ROOM)).await?;
    Ok(fixture)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_link_closing_a_circle_reaches_every_room_of_the_circle() -> TestResult {
    let fixture = upgraded_twice("long-circle").await?;
    assert_eq!(fixture.row(ROOM)?["successor"]["roomId"], json!(NEW_ROOM));

    let outcome = fixture.sync_room(THIRD_ROOM, successor(ROOM)).await?;

    assert!(outcome.changed_rooms.contains(&room_id(ROOM)));
    assert!(outcome.changed_rooms.contains(&room_id(NEW_ROOM)));
    for room in [ROOM, NEW_ROOM, THIRD_ROOM] {
        assert_eq!(fixture.row(room)?["successor"], serde_json::Value::Null);
    }
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn forgetting_a_room_of_a_circle_gives_the_others_their_links_back() -> TestResult {
    let fixture = upgraded_twice("forget-in-circle").await?;
    fixture.sync_room(THIRD_ROOM, successor(ROOM)).await?;
    fixture.model.forget_room(room_id(THIRD_ROOM)).await?;
    assert_eq!(fixture.row(ROOM)?["successor"]["roomId"], json!(NEW_ROOM));
    assert_eq!(
        fixture.row(NEW_ROOM)?["successor"]["roomId"],
        json!(THIRD_ROOM)
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_link_going_away_gives_the_rooms_behind_it_theirs_back() -> TestResult {
    let fixture = upgraded_twice("link-gone").await?;
    fixture.sync_room(THIRD_ROOM, successor(ROOM)).await?;
    let without_a_tombstone =
        json!({ "initial": true, "required_state": [member(ME, "join", None)] });
    fixture.sync_room(THIRD_ROOM, without_a_tombstone).await?;
    assert_eq!(fixture.row(ROOM)?["successor"]["roomId"], json!(NEW_ROOM));
    assert_eq!(
        fixture.row(THIRD_ROOM)?["successor"],
        serde_json::Value::Null
    );
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_pointing_at_itself_has_no_successor() -> TestResult {
    let fixture = Fixture::new("self-link").await?;
    fixture.sync_room(ROOM, successor(ROOM)).await?;
    assert_eq!(fixture.row(ROOM)?["successor"], serde_json::Value::Null);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_forgotten_room_leaves_the_list_and_the_store() -> TestResult {
    let fixture = Fixture::new("forget").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    fixture.model.forget_room(room_id(ROOM)).await?;
    assert_eq!(fixture.try_row(ROOM)?, None);
    assert_eq!(fixture.model.membership(room_id(ROOM)).await?, None);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_rows_come_back_after_a_restart() -> TestResult {
    let fixture = Fixture::new("restart").await?;
    fixture.joined(ROOM, vec![text("$a", "one")]).await?;
    let before = fixture.row(ROOM)?;
    let fixture = fixture.reopened().await?;
    assert_eq!(fixture.row(ROOM)?, before);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_clear_issued_during_a_mark_reaches_the_server_after_it() -> TestResult {
    let writes = Arc::new(UnreadMarkWrites::default());
    let sent = Arc::new(Mutex::new(Vec::new()));
    let entered = Arc::new(Notify::new());
    let release = Arc::new(Notify::new());
    let mark = tokio::spawn({
        let writes = writes.clone();
        let sent = sent.clone();
        let entered = entered.clone();
        let release = release.clone();
        async move {
            writes
                .run(true, |write| async move {
                    entered.notify_one();
                    release.notified().await;
                    sent.lock().map_err(|_| ())?.push(write.unread);
                    Ok::<(), ()>(())
                })
                .await
        }
    });
    entered.notified().await;
    let clear = tokio::spawn({
        let writes = writes.clone();
        let sent = sent.clone();
        async move {
            writes
                .run(false, |write| async move {
                    sent.lock().map_err(|_| ())?.push(write.unread);
                    Ok::<(), ()>(())
                })
                .await
        }
    });
    tokio::task::yield_now().await;
    release.notify_one();
    let _ = mark.await?;
    let _ = clear.await?;
    assert_eq!(*sent.lock().map_err(|_| "poisoned")?, [true, false]);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_write_that_waited_its_turn_sends_the_latest_wish() -> TestResult {
    let writes = Arc::new(UnreadMarkWrites::default());
    let sent = Arc::new(Mutex::new(Vec::new()));
    let entered = Arc::new(Notify::new());
    let release = Arc::new(Notify::new());
    let first = tokio::spawn({
        let writes = writes.clone();
        let entered = entered.clone();
        let release = release.clone();
        async move {
            writes
                .run(false, |_| async move {
                    entered.notify_one();
                    release.notified().await;
                    Ok::<(), ()>(())
                })
                .await
        }
    });
    entered.notified().await;
    let waiting = tokio::spawn({
        let writes = writes.clone();
        let sent = sent.clone();
        async move {
            writes
                .run(true, |write| async move {
                    sent.lock().map_err(|_| ())?.push(write.unread);
                    Ok::<(), ()>(())
                })
                .await
        }
    });
    tokio::task::yield_now().await;
    let later = writes.run(false, |write| {
        let sent = sent.clone();
        async move {
            sent.lock().map_err(|_| ())?.push(write.unread);
            Ok::<(), ()>(())
        }
    });
    tokio::pin!(later);
    assert!(futures_util::poll!(&mut later).is_pending());
    release.notify_one();
    let _ = first.await?;
    let _ = waiting.await?;
    let _ = later.await;
    assert_eq!(*sent.lock().map_err(|_| "poisoned")?, [false, false]);
    Ok(())
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_mark_still_counts_as_possibly_on_the_server() -> TestResult {
    let writes = UnreadMarkWrites::default();
    let failed: Result<(), ()> = writes.run(true, |_| async { Err(()) }).await;
    assert!(failed.is_err());
    let seen = Mutex::new(None);
    writes
        .run(false, |write| {
            let stored = seen.lock().map(|mut seen| *seen = Some(write));
            async move { stored.map_err(|_| ()) }
        })
        .await
        .map_err(|()| "the clear failed")?;
    assert_eq!(
        *seen.lock().map_err(|_| "poisoned")?,
        Some(MarkWrite {
            unread: false,
            may_be_marked: true,
        })
    );
    Ok(())
}

#[test]
fn a_clear_of_a_room_nothing_marked_needs_no_request() {
    let clear = MarkWrite {
        unread: false,
        may_be_marked: false,
    };
    assert_eq!(mark_requests(clear, false, false), MarkRequests::default());
    assert_eq!(
        mark_requests(clear, true, true),
        MarkRequests {
            stable: Some(false),
            unstable: Some(false),
        }
    );
    assert_eq!(
        mark_requests(clear, false, true),
        MarkRequests {
            stable: Some(false),
            unstable: Some(false),
        }
    );
}

#[test]
fn a_mark_only_ever_sets_the_stable_flag() {
    let mark = MarkWrite {
        unread: true,
        may_be_marked: true,
    };
    assert_eq!(
        mark_requests(mark, false, true),
        MarkRequests {
            stable: Some(true),
            unstable: None,
        }
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_accepted_write_shows_without_waiting_for_sync() -> TestResult {
    let fixture = Fixture::new("accepted").await?;
    fixture.joined(ROOM, Vec::new()).await?;
    let raw = ruma::serde::Raw::new(&json!({
        "type": "m.marked_unread",
        "content": { "unread": true },
    }))?
    .cast_unchecked();
    fixture
        .model
        .accept_room_account_data(&room_id(ROOM), "m.marked_unread".into(), raw)
        .await?;
    assert_eq!(fixture.row(ROOM)?["isMarkedUnread"], json!(true));
    Ok(())
}

/// Sharing from other apps offers only rooms the user may write in.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_row_tells_whether_the_user_may_send_messages() -> TestResult {
    let fixture = Fixture::new("may-send").await?;
    fixture.joined(ROOM, Vec::new()).await?;
    assert_eq!(fixture.row(ROOM)?["canSendMessages"], json!(true));

    let announcements = |events_default: i64| {
        state_event(
            "m.room.power_levels",
            "",
            json!({ "users": { BOB: 100 }, "events_default": events_default }),
        )
    };
    let mut changes = fixture.model.subscribe();
    fixture
        .sync_room(ROOM, json!({ "required_state": [announcements(50)] }))
        .await?;
    next_change(&mut changes).await?;
    assert_eq!(fixture.row(ROOM)?["canSendMessages"], json!(false));

    fixture
        .sync_room(ROOM, json!({ "required_state": [announcements(0)] }))
        .await?;
    next_change(&mut changes).await?;
    assert_eq!(fixture.row(ROOM)?["canSendMessages"], json!(true));
    Ok(())
}

fn create_event(sender: &str, content: serde_json::Value) -> serde_json::Value {
    let mut create = state_event("m.room.create", "", content);
    create["sender"] = json!(sender);
    create
}

fn power_levels(content: serde_json::Value) -> serde_json::Value {
    state_event("m.room.power_levels", "", content)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn who_may_send_messages_follows_the_rules_of_the_room_version() -> TestResult {
    let restricted = json!({ "events_default": 100, "users": { BOB: 100 } });
    let cases = [
        (
            "users_default lifts everyone without a level of their own",
            vec![power_levels(
                json!({ "users_default": 50, "events_default": 50 }),
            )],
            true,
        ),
        (
            "a level of their own is not lifted by users_default",
            vec![power_levels(json!({
                "users_default": 50,
                "users": { ME: 0 },
                "events_default": 50,
            }))],
            false,
        ),
        (
            "m.room.message in events outranks a lower events_default",
            vec![power_levels(json!({
                "events_default": 0,
                "events": { "m.room.message": 50 },
            }))],
            false,
        ),
        (
            "m.room.message in events outranks a higher events_default",
            vec![power_levels(json!({
                "events_default": 100,
                "events": { "m.room.message": 0 },
            }))],
            true,
        ),
        (
            "since version 12 the creator holds power the levels do not list",
            vec![
                create_event(ME, json!({ "room_version": "12" })),
                power_levels(restricted.clone()),
            ],
            true,
        ),
        (
            "since version 12 additional creators hold it too",
            vec![
                create_event(
                    BOB,
                    json!({ "room_version": "12", "additional_creators": [ME] }),
                ),
                power_levels(json!({ "events_default": 100 })),
            ],
            true,
        ),
        (
            "before version 12 the creator holds only the power listed",
            vec![
                create_event(ME, json!({ "room_version": "11" })),
                power_levels(restricted.clone()),
            ],
            false,
        ),
        (
            "before version 12 additional creators mean nothing",
            vec![
                create_event(
                    BOB,
                    json!({ "room_version": "11", "additional_creators": [ME] }),
                ),
                power_levels(restricted.clone()),
            ],
            false,
        ),
        // The share picker leaves out replaced rooms by their successor, so
        // the tombstone changes nothing about what the levels allow.
        (
            "a tombstone leaves sending as the levels allow it",
            vec![
                power_levels(json!({ "events_default": 0 })),
                state_event(
                    "m.room.tombstone",
                    "",
                    json!({ "body": "moved", "replacement_room": NEW_ROOM }),
                ),
            ],
            true,
        ),
        (
            "a tombstone grants nothing the levels do not",
            vec![
                power_levels(restricted.clone()),
                state_event(
                    "m.room.tombstone",
                    "",
                    json!({ "body": "moved", "replacement_room": NEW_ROOM }),
                ),
            ],
            false,
        ),
    ];

    let fixture = Fixture::new("may-send-rules").await?;
    for (index, (case, state, may_send)) in cases.into_iter().enumerate() {
        let room = format!("!case{index}:localhost");
        let mut entry = joined_room(Vec::new());
        if let Some(required_state) = entry["required_state"].as_array_mut() {
            required_state.extend(state);
        }
        fixture.sync_room(&room, entry).await?;
        let row = fixture.row(&room)?;
        assert_eq!(row["canSendMessages"], json!(may_send), "{case}");
        if case.contains("tombstone") {
            assert_eq!(row["successor"]["roomId"], json!(NEW_ROOM), "{case}");
        }
    }
    Ok(())
}
