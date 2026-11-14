use super::{accept_room_invite, invite_user_to_room, leave_room, reject_room_invite, report_room};
use crate::accounts::Account;
use crate::crypto::test_server::ALICE;
use crate::ops::set_room_direct;
use crate::runtime::testing::{App, member, new_room, state_event};
use meteor_dto::ErrorCode;
use meteor_net::testing::Route;
use ruma::{RoomId, events::room::member::MembershipState};
use serde_json::{Value, json};
use std::sync::Arc;

const BOB: &str = "@bob:localhost";
const ROOM: &str = "!room:localhost";

async fn in_room(test: &str) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let members = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    let mut entry = new_room(members, false);
    entry["joined_count"] = json!(2);
    app.sync_rooms(json!({ ROOM: entry })).await;
    (app, account)
}

async fn invited(test: &str, is_direct: bool) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    let invite_state = json!({ "invite_state": [{
        "type": "m.room.member",
        "state_key": ALICE,
        "sender": BOB,
        "content": { "membership": "invite", "is_direct": is_direct },
    }] });
    app.sync_rooms(json!({ ROOM: invite_state })).await;
    (app, account)
}

fn requests(app: &App, text: &str) -> Vec<Value> {
    let state = app.server.state();
    let matching = state
        .requests
        .iter()
        .filter(|(line, _)| line.contains(text));
    matching.map(|(_, body)| body.clone()).collect()
}

fn answer(app: &App, text: &'static str, route: Route) {
    app.server.state().failures.push((text, route));
}

fn forbidden() -> Route {
    Route::with_status(
        "403 Forbidden",
        json!({ "errcode": "M_FORBIDDEN", "error": "no" }),
    )
}

fn server_error() -> Route {
    Route::with_status(
        "500 Internal Server Error",
        json!({ "errcode": "M_UNKNOWN", "error": "broken" }),
    )
}

async fn membership(account: &Account, room: &str) -> Option<MembershipState> {
    let session = account.session()?;
    let room = RoomId::parse(room).ok()?;
    session.rooms.membership(room).await.ok()?
}

fn listed(account: &Account, room: &str) -> bool {
    account.session().is_some_and(|session| {
        let snapshot = session.rooms.snapshot();
        snapshot.rows.iter().any(|row| row.room_id == room)
    })
}

fn heard_membership(app: &App, room: &str) -> Vec<Value> {
    let heard = app.heard.named("own_membership_changed");
    let about_room = heard.into_iter().filter(|data| data["roomId"] == room);
    about_room.map(|data| data["membership"].clone()).collect()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_names_the_user_to_the_server() {
    let (app, account) = in_room("invite").await;

    let invited = invite_user_to_room(&account, ROOM, " @carol:localhost ").await;

    assert!(invited.is_ok(), "{invited:?}");
    assert_eq!(requests(&app, "/invite")[0]["user_id"], "@carol:localhost");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nobody_invites_to_a_room_they_are_not_in() {
    let (app, account) = invited("invite-not-joined", false).await;

    let code = invite_user_to_room(&account, ROOM, BOB).await.err();

    assert_eq!(code.map(|error| error.code), Some(ErrorCode::Forbidden));
    assert!(requests(&app, "/invite").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_unknown_room_is_told_apart_from_a_bad_one() {
    let (_app, account) = in_room("invite-unknown").await;

    let unknown = invite_user_to_room(&account, "!else:localhost", BOB).await;
    let bad = invite_user_to_room(&account, "room", BOB).await;
    let bad_user = invite_user_to_room(&account, ROOM, "bob").await;

    assert_eq!(
        unknown.err().map(|error| error.code),
        Some(ErrorCode::NotFound)
    );
    assert_eq!(bad.err().map(|error| error.code), Some(ErrorCode::Invalid));
    assert_eq!(
        bad_user.err().map(|error| error.code),
        Some(ErrorCode::Invalid)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_accepted_invite_counts_before_sync_says_so() {
    let (app, account) = invited("accept", false).await;

    let accepted = accept_room_invite(&account, ROOM).await;

    assert!(accepted.is_ok(), "{accepted:?}");
    assert_eq!(requests(&app, "/join ").len(), 1);
    assert_eq!(
        membership(&account, ROOM).await,
        Some(MembershipState::Join)
    );
    assert_eq!(heard_membership(&app, ROOM).last(), Some(&json!("joined")));
    assert!(requests(&app, "/account_data/m.direct").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn only_an_invite_can_be_accepted() {
    let (app, account) = in_room("accept-joined").await;

    let code = accept_room_invite(&account, ROOM).await.err();

    assert_eq!(code.map(|error| error.code), Some(ErrorCode::Invalid));
    assert!(requests(&app, "/join ").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_join_leaves_the_invite_as_it_was() {
    let (app, account) = invited("accept-failed", false).await;
    let refused = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
    answer(&app, "/join ", Route::with_status("403 Forbidden", refused));

    assert!(accept_room_invite(&account, ROOM).await.is_err());

    assert_eq!(
        membership(&account, ROOM).await,
        Some(MembershipState::Invite)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn accepting_an_invite_outlasts_a_failing_server() {
    let (app, account) = invited("accept-outlasts", false).await;
    answer(&app, "/join ", server_error());

    let accepted = accept_room_invite(&account, ROOM).await;

    assert!(accepted.is_ok(), "{accepted:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_accepted_invite_to_a_direct_chat_lands_in_m_direct() {
    let (app, account) = invited("accept-direct", true).await;
    let members = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    app.server.state().members.insert(ROOM.to_owned(), members);

    let accepted = accept_room_invite(&account, ROOM).await;

    assert!(accepted.is_ok(), "{accepted:?}");
    let stored = app.server.state().account_data["m.direct"].clone();
    assert_eq!(stored, json!({ BOB: [ROOM] }));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_direct_chat_that_can_not_be_marked_is_joined_all_the_same() {
    let (app, account) = invited("accept-direct-unmarked", true).await;
    answer(&app, "/members", forbidden());

    let accepted = accept_room_invite(&account, ROOM).await;

    assert!(accepted.is_ok(), "{accepted:?}");
    assert_eq!(
        membership(&account, ROOM).await,
        Some(MembershipState::Join)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_turned_down_invite_is_left_and_forgotten() {
    let (app, account) = invited("reject", false).await;

    let rejected = reject_room_invite(&account, ROOM).await;

    assert!(rejected.is_ok(), "{rejected:?}");
    assert_eq!(requests(&app, "/leave").len(), 1);
    assert_eq!(requests(&app, "/forget").len(), 1);
    assert_eq!(membership(&account, ROOM).await, None);
    assert!(!listed(&account, ROOM));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_invite_that_can_not_be_forgotten_is_still_turned_down() {
    let (app, account) = invited("reject-unforgotten", false).await;
    answer(&app, "/forget", server_error());

    let rejected = reject_room_invite(&account, ROOM).await;

    assert!(rejected.is_ok(), "{rejected:?}");
    assert_eq!(
        membership(&account, ROOM).await,
        Some(MembershipState::Leave)
    );
    assert!(!listed(&account, ROOM));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_left_room_is_gone_before_sync_says_so() {
    let (app, account) = in_room("leave").await;

    let left = leave_room(&account, ROOM).await;

    assert!(left.is_ok(), "{left:?}");
    assert_eq!(requests(&app, "/leave").len(), 1);
    assert!(requests(&app, "/forget").is_empty());
    assert_eq!(
        membership(&account, ROOM).await,
        Some(MembershipState::Leave)
    );
    assert!(!listed(&account, ROOM));
    assert_eq!(heard_membership(&app, ROOM).last(), Some(&json!("left")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_does_not_let_a_room_go_counts_as_left() {
    let (app, account) = in_room("leave-forbidden").await;
    answer(&app, "/leave", forbidden());

    let left = leave_room(&account, ROOM).await;

    assert!(left.is_ok(), "{left:?}");
    assert_eq!(
        membership(&account, ROOM).await,
        Some(MembershipState::Leave)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_leave_keeps_the_room() {
    let (app, account) = in_room("leave-failed").await;
    answer(&app, "/leave", server_error());

    assert!(leave_room(&account, ROOM).await.is_err());

    assert_eq!(
        membership(&account, ROOM).await,
        Some(MembershipState::Join)
    );
    assert!(listed(&account, ROOM));
}

async fn upgraded(app: &App) {
    let older = "!older:localhost";
    let oldest = "!oldest:localhost";
    let created_from = |room: &str| {
        state_event(
            "m.room.create",
            "",
            json!({ "predecessor": { "room_id": room }, "room_version": "11" }),
        )
    };
    let joined = member(ALICE, "join", None);
    let room = new_room(vec![joined.clone(), created_from(older)], false);
    let middle = new_room(vec![joined.clone(), created_from(oldest)], false);
    let first = new_room(vec![joined], false);
    app.sync_rooms(json!({ ROOM: room, older: middle, oldest: first }))
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn leaving_a_room_leaves_the_rooms_it_replaced() {
    let (app, account) = in_room("leave-predecessors").await;
    upgraded(&app).await;

    let left = leave_room(&account, ROOM).await;

    assert!(left.is_ok(), "{left:?}");
    assert_eq!(requests(&app, "/leave").len(), 3);
    assert_eq!(
        membership(&account, "!oldest:localhost").await,
        Some(MembershipState::Leave)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_room_that_stays_does_not_fail_leaving() {
    let (app, account) = in_room("leave-predecessor-failed").await;
    upgraded(&app).await;
    answer(&app, "!older", server_error());

    let left = leave_room(&account, ROOM).await;

    assert!(left.is_ok(), "{left:?}");
    assert_eq!(
        membership(&account, ROOM).await,
        Some(MembershipState::Leave)
    );
    assert_eq!(
        membership(&account, "!older:localhost").await,
        Some(MembershipState::Join)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_can_be_reported_without_being_known() {
    let (app, account) = in_room("report").await;

    let reported = report_room(&account, "!gone:localhost", " spam ").await;

    assert!(reported.is_ok(), "{reported:?}");
    assert_eq!(requests(&app, "/report")[0]["reason"], "spam");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_of_two_turns_direct_and_back() {
    let (app, account) = in_room("set-direct").await;
    let members = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    app.server.state().members.insert(ROOM.to_owned(), members);
    let elsewhere = json!({ "@carol:localhost": ["!carol:localhost"] });
    app.server
        .state()
        .account_data
        .insert("m.direct".to_owned(), elsewhere.clone());

    let set = set_room_direct(&account, ROOM, true).await;

    assert!(set.is_ok(), "{set:?}");
    let stored = app.server.state().account_data["m.direct"].clone();
    assert_eq!(stored[BOB], json!([ROOM]));

    let unset = set_room_direct(&account, ROOM, false).await;

    assert!(unset.is_ok(), "{unset:?}");
    let stored = app.server.state().account_data["m.direct"].clone();
    assert_eq!(stored, elsewhere);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_bigger_room_does_not_turn_direct() {
    let app = App::start("set-direct-group").await;
    let account = app.login("alice").await;
    let mut entry = new_room(vec![member(ALICE, "join", None)], false);
    entry["joined_count"] = json!(3);
    app.sync_rooms(json!({ ROOM: entry })).await;

    let code = set_room_direct(&account, ROOM, true).await.err();

    assert_eq!(code.map(|error| error.code), Some(ErrorCode::Invalid));
    assert!(requests(&app, "/account_data/m.direct").is_empty());
}
