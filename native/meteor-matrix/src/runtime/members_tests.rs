use super::{arrivals, recipients_change, reload_members};
use crate::crypto::{
    pause,
    test_server::{ALICE, BOB},
};
use crate::runtime::Session;
use crate::runtime::testing::{App, member, new_room};
use matrix_sdk_crypto::EncryptionSettings;
use meteor_net::SendOptions;
use ruma::{
    OwnedUserId, RoomId, UserId, events::room::member::MembershipState, owned_user_id, room_id,
    serde::Raw,
};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::Arc,
};

const ROOM: &str = "!room:localhost";
const CAROL: &str = "@carol:localhost";

fn room() -> &'static RoomId {
    room_id!("!room:localhost")
}

/// An encrypted room of Alice and Bob, with a room key in use.
async fn room_with_a_key(name: &str) -> (App, Arc<Session>) {
    let app = App::start(name).await;
    let account = app.login("alice").await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    app.sync_rooms(json!({ ROOM: new_room(members, true) }))
        .await;
    share_a_key(&session).await;
    (app, session)
}

async fn share_a_key(session: &Session) {
    let machine = session.crypto.machine();
    let shared = machine
        .share_room_key(room(), std::iter::empty(), EncryptionSettings::default())
        .await;
    assert!(shared.is_ok(), "{shared:?}");
}

async fn key_is_in_use(session: &Session) -> bool {
    let machine = session.crypto.machine();
    match machine.store().get_outbound_group_session(room()).await {
        Ok(Some(session)) => !session.invalidated(),
        Ok(None) => false,
        Err(error) => panic!("{error}"),
    }
}

fn state_update(events: Vec<Value>) -> Value {
    json!({ ROOM: { "required_state": events, "timeline": [] } })
}

/// As a timeline event, which real servers give a `prev_content`.
fn timeline_update(event: Value, before: &str) -> Value {
    let mut event = event;
    event["unsigned"] = json!({ "prev_content": { "membership": before } });
    json!({ ROOM: { "required_state": [], "timeline": [event] } })
}

fn from(sender: &str, mut event: Value) -> Value {
    event["sender"] = json!(sender);
    event
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_in_required_state_keeps_the_room_key() {
    let (app, session) = room_with_a_key("name-in-state").await;
    let renamed = member(BOB, "join", Some("Robert"));
    app.sync_rooms(state_update(vec![renamed])).await;
    assert!(key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_in_the_timeline_keeps_the_room_key() {
    let (app, session) = room_with_a_key("name-in-timeline").await;
    let renamed = member(BOB, "join", Some("Robert"));
    app.sync_rooms(timeline_update(renamed, "join")).await;
    assert!(key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_accepted_invite_keeps_the_room_key_as_the_recipients_stay() {
    let (app, session) = room_with_a_key("accepted-invite").await;
    let invited = member(CAROL, "invite", None);
    app.sync_rooms(state_update(vec![invited])).await;
    share_a_key(&session).await;
    let joined = member(CAROL, "join", None);
    app.sync_rooms(timeline_update(joined, "invite")).await;
    assert!(key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_leaving_ends_the_room_key() {
    let (app, session) = room_with_a_key("leaving").await;
    let left = from(BOB, member(BOB, "leave", None));
    app.sync_rooms(timeline_update(left, "join")).await;
    assert!(!key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_kicked_by_the_user_ends_the_room_key() {
    let (app, session) = room_with_a_key("kicked").await;
    let kicked = from(ALICE, member(BOB, "leave", None));
    app.sync_rooms(timeline_update(kicked, "join")).await;
    assert!(!key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_banned_ends_the_room_key() {
    let (app, session) = room_with_a_key("banned").await;
    let banned = from(ALICE, member(BOB, "ban", None));
    app.sync_rooms(state_update(vec![banned])).await;
    assert!(!key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_joining_ends_the_room_key() {
    let (app, session) = room_with_a_key("joining").await;
    let joined = from(CAROL, member(CAROL, "join", None));
    app.sync_rooms(timeline_update(joined, "leave")).await;
    assert!(!key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_invited_ends_the_room_key() {
    let (app, session) = room_with_a_key("inviting").await;
    let invited = member(CAROL, "invite", None);
    app.sync_rooms(state_update(vec![invited])).await;
    assert!(!key_is_in_use(&session).await);
}

/// A timeline event reaches the store as well, or the member coming back
/// would look like one who never left.
#[tokio::test(crate = "crate::testing::scoped")]
async fn coming_back_after_leaving_in_the_timeline_ends_the_next_room_key() {
    let (app, session) = room_with_a_key("coming-back").await;
    let left = from(BOB, member(BOB, "leave", None));
    app.sync_rooms(timeline_update(left, "join")).await;
    share_a_key(&session).await;
    assert!(key_is_in_use(&session).await);

    let back = from(BOB, member(BOB, "join", Some("Bob")));
    app.sync_rooms(state_update(vec![back])).await;
    assert!(!key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn members_the_sync_brings_up_are_tracked_before_it_is_stored() {
    let (app, session) = room_with_a_key("tracking").await;
    let tracked = session.crypto.machine().tracked_users().await;
    assert!(tracked.is_ok_and(|users| users.contains(&owned_user_id!("@bob:localhost"))));
    drop(app);
}

async fn reload_answering(app: &App, session: &Session, members: Vec<Value>) {
    app.server.state().members.insert(ROOM.to_owned(), members);
    let reloaded = reload_members(session, room(), SendOptions::until_cancelled()).await;
    assert!(reloaded.is_ok(), "{reloaded:?}");
}

async fn membership_of(session: &Session, user: &str) -> Option<MembershipState> {
    let Ok(user_id) = UserId::parse(user) else {
        panic!("{user}");
    };
    let row = session
        .store
        .read(move |tx| tx.member(room(), &user_id))
        .await;
    match row {
        Ok(row) => row.map(|row| row.membership),
        Err(error) => panic!("{error}"),
    }
}

/// `update` reaches the store while the answer to a reload that found Bob
/// joined is on its way.
async fn reload_overtaken_by(app: &App, session: &Session, update: Value) {
    let stale = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    app.server.state().members.insert(ROOM.to_owned(), stale);
    let held = app.server.requests.hold("/members");
    let reloading = reload_members(session, room(), SendOptions::until_cancelled());
    let overtaking = async {
        held.until_arrived().await;
        app.sync_rooms(update).await;
        held.release();
    };
    let (reloaded, ()) = tokio::join!(reloading, overtaking);
    assert!(reloaded.is_ok(), "{reloaded:?}");
}

fn gone(membership: &str) -> Value {
    member(BOB, membership, None)
}

fn message() -> Value {
    json!({
        "type": "m.room.message",
        "sender": BOB,
        "event_id": "$after-the-gap",
        "origin_server_ts": 2,
        "content": { "msgtype": "m.text", "body": "hello" },
    })
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_older_than_a_leave_in_the_state_keeps_them_gone() {
    let (app, session) = room_with_a_key("stale-leave").await;
    reload_overtaken_by(&app, &session, state_update(vec![gone("leave")])).await;
    assert_eq!(
        membership_of(&session, BOB).await,
        Some(MembershipState::Leave)
    );
    assert_recipients(&session, &[ALICE]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_older_than_a_ban_in_the_timeline_keeps_them_gone() {
    let (app, session) = room_with_a_key("stale-ban").await;
    reload_overtaken_by(&app, &session, timeline_update(gone("ban"), "join")).await;
    assert_eq!(
        membership_of(&session, BOB).await,
        Some(MembershipState::Ban)
    );
    assert_recipients(&session, &[ALICE]).await;
}

/// Who a new room key goes to, which is who the store says is in the room.
async fn assert_recipients(session: &Session, expected: &[&str]) {
    let rows = session.store.read(|tx| tx.members(room())).await;
    let Ok(rows) = rows else {
        panic!("{rows:?}");
    };
    let active: Vec<String> = rows
        .into_iter()
        .filter(|row| {
            matches!(
                row.membership,
                MembershipState::Join | MembershipState::Invite
            )
        })
        .map(|row| row.user_id.to_string())
        .collect();
    assert_eq!(active, expected);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_overtaken_answer_still_counts_for_the_members_sync_left_alone() {
    let (app, session) = room_with_a_key("stale-others").await;
    let stale = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
        member(CAROL, "join", Some("Carol")),
    ];
    app.server.state().members.insert(ROOM.to_owned(), stale);
    let held = app.server.requests.hold("/members");
    let reloading = reload_members(&session, room(), SendOptions::until_cancelled());
    let overtaking = async {
        held.until_arrived().await;
        app.sync_rooms(state_update(vec![gone("leave")])).await;
        held.release();
    };
    let (reloaded, ()) = tokio::join!(reloading, overtaking);
    assert!(reloaded.is_ok(), "{reloaded:?}");
    assert_recipients(&session, &[ALICE, CAROL]).await;
}

async fn active_after_being_overtaken_by(name: &str, membership: &str) -> BTreeSet<OwnedUserId> {
    let (app, session) = room_with_a_key(name).await;
    let asked = session.rooms.members_asked(room()).await;
    let Ok(asked) = asked else {
        panic!("{asked:?}");
    };
    app.sync_rooms(state_update(vec![gone(membership)])).await;
    let stale = member(BOB, "leave", None);
    let stale = Raw::from_json_string(stale.to_string());
    let Ok(stale) = stale else {
        panic!("{stale:?}");
    };
    let found = session
        .rooms
        .members_found(room(), asked.into(), vec![stale].into())
        .await;
    match found {
        Ok(found) => found.active,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn who_is_active_goes_by_sync_for_a_member_it_moved_on() {
    let bob = owned_user_id!("@bob:localhost");
    let joined = active_after_being_overtaken_by("active-joined", "join").await;
    assert!(joined.contains(&bob), "{joined:?}");
    let banned = active_after_being_overtaken_by("active-banned", "ban").await;
    assert!(!banned.contains(&bob), "{banned:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_while_asking_leaves_the_members_incomplete() {
    let (app, session) = room_with_a_key("stale-gap").await;
    let gap = json!({ ROOM: {
        "required_state": [],
        "timeline": [message()],
        "limited": true,
        "prev_batch": "before-the-gap",
    }});
    reload_overtaken_by(&app, &session, gap).await;
    let stored = session.store.read(|tx| tx.room(room())).await;
    assert!(
        matches!(&stored, Ok(Some(room)) if !room.members_complete),
        "{stored:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_nothing_overtook_makes_the_members_complete() {
    let (app, session) = room_with_a_key("complete").await;
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    reload_answering(&app, &session, members).await;
    let stored = session.store.read(|tx| tx.room(room())).await;
    assert!(
        matches!(&stored, Ok(Some(room)) if room.members_complete),
        "{stored:?}"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_full_reload_that_finds_the_same_members_keeps_the_room_key() {
    let (app, session) = room_with_a_key("reload-same").await;
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Robert")),
    ];
    reload_answering(&app, &session, members).await;
    assert!(key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_full_reload_that_finds_someone_gone_ends_the_room_key() {
    let (app, session) = room_with_a_key("reload-gone").await;
    let members = vec![member(ALICE, "join", None), member(BOB, "leave", None)];
    reload_answering(&app, &session, members).await;
    assert!(!key_is_in_use(&session).await);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_full_reload_that_finds_someone_unseen_ends_the_room_key() {
    let (app, session) = room_with_a_key("reload-unseen").await;
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
        member(CAROL, "leave", None),
    ];
    reload_answering(&app, &session, members).await;
    assert!(!key_is_in_use(&session).await);
}

#[test]
fn someone_coming_and_going_within_a_response_counts() {
    let bob = owned_user_id!("@bob:localhost");
    let stored = BTreeMap::from([(bob.clone(), MembershipState::Join)]);
    let transitions = vec![
        (bob.clone(), MembershipState::Leave),
        (bob.clone(), MembershipState::Join),
    ];
    assert!(recipients_change(stored.clone(), transitions));
    assert!(!recipients_change(
        stored,
        vec![(bob, MembershipState::Join)]
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn members_asked_for_before_a_change_do_not_pass_for_complete() {
    let (_app, session) = room_with_a_key("members-outdated-in-flight").await;
    let room = room_id!("!room:localhost");
    let asked = session.rooms.members_asked(room).await;
    let Ok(asked) = asked else {
        panic!("{asked:?}");
    };

    let marked = session.rooms.mark_members_outdated(room).await;
    assert!(marked.is_ok(), "{marked:?}");
    let stored = session
        .rooms
        .store_all_members(room, asked.into(), Vec::new().into())
        .await;
    assert!(stored.is_ok(), "{stored:?}");

    let row = session.store.read(move |tx| tx.room(room)).await;
    assert!(matches!(row, Ok(Some(row)) if !row.members_complete));
}

fn bob() -> OwnedUserId {
    owned_user_id!("@bob:localhost")
}

fn carol() -> OwnedUserId {
    owned_user_id!("@carol:localhost")
}

#[test]
fn accepting_an_invite_is_an_arrival() {
    let stored = BTreeMap::from([(carol(), MembershipState::Invite)]);
    let arrived = arrivals(&stored, &[(carol(), MembershipState::Join)]);
    assert_eq!(arrived, BTreeSet::from([carol()]));
}

#[test]
fn someone_never_seen_is_an_arrival() {
    let arrived = arrivals(&BTreeMap::new(), &[(carol(), MembershipState::Invite)]);
    assert_eq!(arrived, BTreeSet::from([carol()]));
}

#[test]
fn being_repeated_or_renamed_is_no_arrival() {
    let stored = BTreeMap::from([(bob(), MembershipState::Join)]);
    let again = [
        (bob(), MembershipState::Join),
        (bob(), MembershipState::Join),
    ];
    assert_eq!(arrivals(&stored, &again), BTreeSet::new());
}

#[test]
fn coming_and_going_in_one_response_leaves_no_arrival() {
    let transitions = [
        (carol(), MembershipState::Join),
        (carol(), MembershipState::Leave),
    ];
    assert_eq!(arrivals(&BTreeMap::new(), &transitions), BTreeSet::new());
}

#[test]
fn leaving_and_coming_back_in_one_response_is_an_arrival() {
    let stored = BTreeMap::from([(bob(), MembershipState::Join)]);
    let transitions = [
        (bob(), MembershipState::Leave),
        (bob(), MembershipState::Join),
    ];
    assert_eq!(arrivals(&stored, &transitions), BTreeSet::from([bob()]));
}

async fn arrived_in_answer(session: &Session, members: Vec<Value>) -> BTreeSet<OwnedUserId> {
    let asked = session.rooms.members_asked(room()).await;
    let Ok(asked) = asked else {
        panic!("{asked:?}");
    };
    let chunk: Vec<_> = members
        .iter()
        .map(|member| match Raw::new(member) {
            Ok(raw) => raw.cast_unchecked(),
            Err(error) => panic!("{error}"),
        })
        .collect();
    let found = session
        .rooms
        .members_found(room(), asked.into(), chunk.into())
        .await;
    match found {
        Ok(found) => found.arrived,
        Err(error) => panic!("{error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn loading_the_members_tells_only_of_those_the_store_had_otherwise() {
    let (app, session) = room_with_a_key("arrived-on-load").await;
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
        member(CAROL, "join", None),
    ];

    let arrived = arrived_in_answer(&session, members).await;

    assert_eq!(arrived, BTreeSet::from([carol()]));
    drop(app);
}

/// The next reload finds who gets the key unchanged, so it can't be left to
/// what comes after the members went in.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reload_stopped_right_after_storing_the_members_ends_the_room_key() {
    let (app, session) = room_with_a_key("stopped-reload").await;
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
        member(CAROL, "join", None),
    ];
    app.server.state().members.insert(ROOM.to_owned(), members);
    let committed = pause::arm("rooms.members.committed");
    let reloading_session = session.clone();
    let reloading = tokio::spawn(async move {
        reload_members(&reloading_session, room(), SendOptions::until_cancelled()).await
    });
    committed.until_arrived().await;
    reloading.abort();
    assert!(matches!(reloading.await, Err(error) if error.is_cancelled()));
    committed.release();

    assert!(!key_is_in_use(&session).await);
}
