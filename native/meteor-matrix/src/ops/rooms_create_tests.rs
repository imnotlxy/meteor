use super::super::direct::DirectChatLocks;
use super::{NewRoom, alias_localpart, create_direct_chat, create_room};
use crate::accounts::Account;
use crate::crypto::pause;
use crate::crypto::test_server::ALICE;
use crate::runtime::testing::{App, member, new_room, state_event};
use meteor_dto::{ErrorCode, JoinRuleData, NewRoomAccessData};
use meteor_net::testing::Route;
use ruma::{RoomId, user_id};
use serde_json::{Value, json};
use std::sync::Arc;

const BOB: &str = "@bob:localhost";
const CAROL: &str = "@carol:localhost";
const CREATED: &str = "!created1:localhost";

fn new_group(name: &str) -> NewRoom {
    NewRoom {
        name: name.to_owned(),
        topic: None,
        alias: None,
        invitees: Vec::new(),
        access: NewRoomAccessData {
            join_rule: JoinRuleData::Invite,
            publish_in_directory: false,
        },
        is_encrypted: false,
        parent_space: None,
    }
}

fn message(id: &str, sender: &str) -> Value {
    json!({
        "type": "m.room.message",
        "event_id": id,
        "sender": sender,
        "origin_server_ts": 5,
        "content": { "msgtype": "m.text", "body": "hello" },
    })
}

async fn signed_in(test: &str) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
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

fn server_error() -> Route {
    Route::with_status(
        "500 Internal Server Error",
        json!({ "errcode": "M_UNKNOWN" }),
    )
}

fn rate_limited(retry_after_ms: u64) -> Route {
    let body = json!({ "errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": retry_after_ms });
    Route::with_status("429 Too Many Requests", body)
}

/// What `/members` says of Alice and of `partner` from now on.
fn members_on_server(app: &App, room: &str, partner: &str, membership: &str) {
    let members = vec![
        member(ALICE, "join", None),
        member(partner, membership, None),
    ];
    app.server.state().members.insert(room.to_owned(), members);
}

fn row(account: &Account, room: &str) -> Option<Value> {
    let session = account.session()?;
    let snapshot = session.rooms.snapshot();
    let row = snapshot.rows.iter().find(|row| row.room_id == room)?;
    serde_json::from_slice(&row.encoded).ok()
}

fn listed(account: &Account, room: &str) -> Value {
    match row(account, room) {
        Some(row) => row,
        None => panic!("{room} is not listed"),
    }
}

/// Has the rooms connection take in `m.direct`, then waits for it to be stored.
async fn sync_direct_chats(app: &App, content: Value) {
    let global = [json!({ "type": "m.direct", "content": content })];
    let extensions = json!({ "account_data": { "global": global } });
    let response = json!({ "extensions": extensions });
    app.server.state().room_responses.push_back(response);
    app.sync_rooms(json!({})).await;
}

async fn sync_chat_with_bob(app: &App, room: &str, bob: &str, stamp: i64) {
    let mut entry = new_room(
        vec![member(ALICE, "join", None), member(BOB, bob, None)],
        false,
    );
    entry["bump_stamp"] = json!(stamp);
    app.sync_rooms(json!({ room: entry })).await;
}

async fn direct(account: &Arc<Account>) -> String {
    match create_direct_chat(account, BOB).await {
        Ok(room) => room,
        Err(error) => panic!("no direct chat: {error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_is_created_as_described() {
    let (app, account) = signed_in("create-described").await;
    let described = NewRoom {
        topic: Some("  books  ".to_owned()),
        alias: Some("#book-club:localhost".to_owned()),
        invitees: vec![format!(" {BOB} ")],
        is_encrypted: true,
        ..new_group("  Book club ")
    };

    let created = create_room(&account, described).await;

    assert!(created.is_ok_and(|created| created.added_to_space));
    let body = &requests(&app, "/createRoom")[0];
    assert_eq!(body["name"], "Book club");
    assert_eq!(body["topic"], "books");
    assert_eq!(body["room_alias_name"], "book-club");
    assert_eq!(body["invite"], json!([BOB]));
    assert_eq!(body["preset"], "private_chat");
    assert_ne!(body["visibility"], "public");
    assert_ne!(body["is_direct"], true);
    assert_eq!(body["initial_state"][0]["type"], "m.room.encryption");
    assert_eq!(
        body["initial_state"][0]["content"]["algorithm"],
        "m.megolm.v1.aes-sha2"
    );
    assert_eq!(body["initial_state"][1], open_call_slot(true));
}

fn open_call_slot(encrypted: bool) -> serde_json::Value {
    let mut slot = json!({
        "type": "org.matrix.msc4143.rtc.slot",
        "state_key": "m.call#ROOM",
        "content": { "status": "open", "application": { "type": "m.call" } },
    });
    if encrypted {
        slot["content"]["encryption"] = json!({ "type": "org.matrix.msc4143.per_member" });
    }
    slot
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_blank_topic_and_alias_stay_out_of_the_request() {
    let (app, account) = signed_in("create-blank").await;
    let described = NewRoom {
        topic: Some("  ".to_owned()),
        alias: Some(" # ".to_owned()),
        ..new_group("Plain")
    };

    assert!(create_room(&account, described).await.is_ok());

    let body = &requests(&app, "/createRoom")[0];
    assert_eq!(body.get("topic"), None);
    assert_eq!(body.get("room_alias_name"), None);
    assert_eq!(body["initial_state"], json!([open_call_slot(false)]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_public_room_can_be_published() {
    let (app, account) = signed_in("create-public").await;
    let described = NewRoom {
        access: NewRoomAccessData {
            join_rule: JoinRuleData::Public,
            publish_in_directory: true,
        },
        ..new_group("Open")
    };

    assert!(create_room(&account, described).await.is_ok());

    let body = &requests(&app, "/createRoom")[0];
    assert_eq!(body["preset"], "public_chat");
    assert_eq!(body["visibility"], "public");
    assert_eq!(
        body.get("initial_state"),
        None,
        "a public room is not open for calls"
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_asks_to_join_says_so_in_its_state() {
    let (app, account) = signed_in("create-knock").await;
    let described = NewRoom {
        access: NewRoomAccessData {
            join_rule: JoinRuleData::Knock,
            publish_in_directory: false,
        },
        ..new_group("Ask first")
    };

    assert!(create_room(&account, described).await.is_ok());

    let body = &requests(&app, "/createRoom")[0];
    assert_eq!(body["preset"], "private_chat");
    assert_eq!(body["initial_state"][0]["type"], "m.room.join_rules");
    assert_eq!(body["initial_state"][0]["content"]["join_rule"], "knock");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_can_not_be_a_room_never_reaches_the_server() {
    let (app, account) = signed_in("create-invalid").await;
    let restricted = NewRoomAccessData {
        join_rule: JoinRuleData::Restricted,
        publish_in_directory: false,
    };
    let refused = [
        new_group("  "),
        NewRoom {
            access: restricted,
            ..new_group("Restricted")
        },
        NewRoom {
            invitees: vec!["nobody".to_owned()],
            ..new_group("Bad invitee")
        },
        NewRoom {
            parent_space: Some("not a room".to_owned()),
            ..new_group("Bad space")
        },
    ];

    for described in refused {
        let code = create_room(&account, described).await.err().map(|e| e.code);
        assert_eq!(code, Some(ErrorCode::Invalid));
    }

    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limit_is_waited_out_and_makes_one_room() {
    let (app, account) = signed_in("create-rate-limited").await;
    answer(&app, "/createRoom", rate_limited(1));
    answer(&app, "/createRoom", rate_limited(1));

    let created = create_room(&account, new_group("Patient")).await;

    assert!(created.is_ok_and(|room| room.room_id == CREATED));
    assert_eq!(requests(&app, "/createRoom").len(), 3);
    assert_eq!(app.server.state().rooms_created, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_rate_limited_direct_chat_is_created_once_it_may() {
    let (app, account) = signed_in("direct-rate-limited").await;
    answer(&app, "/createRoom", rate_limited(1));

    assert_eq!(direct(&account).await, CREATED);

    assert_eq!(requests(&app, "/createRoom").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_error_could_have_made_the_room_so_it_is_not_sent_again() {
    let (app, account) = signed_in("create-server-error").await;
    let asks_to_wait = server_error().with_header("retry-after", "0");
    answer(&app, "/createRoom", asks_to_wait);

    let created = create_room(&account, new_group("Once")).await;

    assert!(created.is_err());
    assert_eq!(requests(&app, "/createRoom").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ending_account_stops_waiting_out_a_rate_limit() {
    let (app, account) = signed_in("create-rate-limit-ended").await;
    let an_hour = 3_600_000;
    answer(&app, "/createRoom", rate_limited(an_hour));
    let session_ending = {
        let tasks = account.tasks().clone();
        let app = &app;
        async move {
            while requests(app, "/createRoom").is_empty() {
                tokio::task::yield_now().await;
            }
            tasks.token().cancel();
        }
    };

    let (created, ()) = tokio::join!(create_room(&account, new_group("Late")), session_ending);

    let code = created.err().map(|error| error.code);
    assert_eq!(code, Some(ErrorCode::SessionEnded));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_taken_alias_is_told_apart_from_other_failures() {
    let (app, account) = signed_in("create-alias-taken").await;
    let taken = Route::with_status(
        "400 Bad Request",
        json!({ "errcode": "M_ROOM_IN_USE", "error": "taken" }),
    );
    answer(&app, "/createRoom", taken);

    let code = create_room(&account, new_group("Taken")).await.err();

    assert_eq!(code.map(|error| error.code), Some(ErrorCode::AddressInUse));
    assert_eq!(row(&account, "!created1:localhost"), None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_created_room_is_listed_when_the_command_returns() {
    let (app, account) = signed_in("create-listed").await;
    let described = NewRoom {
        invitees: vec![BOB.to_owned()],
        is_encrypted: true,
        ..new_group("Listed")
    };

    let room = match create_room(&account, described).await {
        Ok(created) => created.room_id,
        Err(error) => panic!("no room: {error:?}"),
    };

    let row = listed(&account, &room);
    assert_eq!(row["name"], "Listed");
    assert_eq!(row["isEncrypted"], true);
    assert_eq!(row["isDirect"], false);
    assert_eq!(row["activeMembersCount"], 2);
    assert_eq!(row["joinedMembersCount"], 1);
    let membership = app.heard.named("own_membership_changed");
    assert!(
        membership
            .iter()
            .any(|data| data["roomId"] == room.as_str() && data["membership"] == "joined"),
        "{membership:?}",
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_takes_over_the_row_of_a_created_room() {
    let (app, account) = signed_in("create-sync-after").await;
    let created = create_room(&account, new_group("Before sync")).await;
    let Ok(created) = created else {
        panic!("no room: {created:?}");
    };
    let room = created.room_id;

    let name = state_event("m.room.name", "", json!({ "name": "From sync" }));
    let mut entry = new_room(vec![member(ALICE, "join", None), name], true);
    entry["timeline"] = json!([message("$own", ALICE)]);
    entry["joined_count"] = json!(3);
    app.sync_rooms(json!({ &room: entry })).await;

    let row = listed(&account, &room);
    assert_eq!(row["name"], "From sync");
    assert_eq!(row["isEncrypted"], true);
    assert_eq!(row["joinedMembersCount"], 3);
    assert_eq!(row["unreadCount"], 0);
    assert_eq!(row["lastMessage"]["eventId"], "$own");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_that_does_not_mention_encryption_leaves_a_created_room_encrypted() {
    let (app, account) = signed_in("create-stays-encrypted").await;
    let described = NewRoom {
        is_encrypted: true,
        ..new_group("Secret")
    };
    let created = create_room(&account, described).await;
    let Ok(created) = created else {
        panic!("no room: {created:?}");
    };
    let room = created.room_id;

    let first = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ &room: first })).await;
    assert_eq!(listed(&account, &room)["isEncrypted"], true);

    let incremental = json!({ "timeline": [message("$later", BOB)] });
    app.sync_rooms(json!({ &room: incremental })).await;
    assert_eq!(listed(&account, &room)["isEncrypted"], true);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_that_arrives_with_the_first_sync_is_unread() {
    let (app, account) = signed_in("create-first-reply").await;
    let created = create_room(&account, new_group("Quick reply")).await;
    let Ok(created) = created else {
        panic!("no room: {created:?}");
    };
    let room = created.room_id;

    let mut entry = new_room(vec![member(ALICE, "join", None)], false);
    entry["timeline"] = json!([message("$reply", BOB)]);
    app.sync_rooms(json!({ &room: entry })).await;

    assert_eq!(listed(&account, &room)["unreadCount"], 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_sync_brought_first_stays() {
    let (app, account) = signed_in("create-sync-first").await;
    let room = "!raced:localhost";
    let name = state_event("m.room.name", "", json!({ "name": "From sync" }));
    app.sync_rooms(json!({ room: new_room(vec![member(ALICE, "join", None), name], false) }))
        .await;
    answer(&app, "/createRoom", Route::ok(json!({ "room_id": room })));
    let heard_before = app.heard.named("own_membership_changed").len();

    let created = create_room(&account, new_group("Local name")).await;

    assert!(created.is_ok());
    assert_eq!(listed(&account, room)["name"], "From sync");
    assert_eq!(
        app.heard.named("own_membership_changed").len(),
        heard_before
    );
}

/// Sync stores the room ahead of the command, but has yet to list it when
/// the command finds it stored.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_sync_stored_but_did_not_list_yet_is_listed_when_the_command_returns() {
    let (app, account) = signed_in("create-sync-unlisted").await;
    let room = "!raced:localhost";
    answer(&app, "/createRoom", Route::ok(json!({ "room_id": room })));
    let stored = pause::arm("rooms.sync.stored");
    let create_meanwhile = async {
        stored.until_arrived().await;
        let created = create_room(&account, new_group("Raced")).await;
        assert!(created.is_ok(), "{created:?}");
        assert_eq!(listed(&account, room)["name"], "From sync");
        stored.release();
    };

    let name = state_event("m.room.name", "", json!({ "name": "From sync" }));
    let entry = new_room(vec![member(ALICE, "join", None), name], false);
    tokio::join!(app.sync_rooms(json!({ room: entry })), create_meanwhile);

    assert_eq!(listed(&account, room)["name"], "From sync");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_direct_chat_invites_the_user_into_an_encrypted_room() {
    let (app, account) = signed_in("direct-created").await;

    let room = direct(&account).await;

    let body = &requests(&app, "/createRoom")[0];
    assert_eq!(body["invite"], json!([BOB]));
    assert_eq!(body["is_direct"], true);
    assert_eq!(body["preset"], "trusted_private_chat");
    assert_eq!(body["initial_state"][0]["type"], "m.room.encryption");
    assert_eq!(body["initial_state"][1], open_call_slot(true));
    let row = listed(&account, &room);
    assert_eq!(row["isDirect"], true);
    assert_eq!(row["isEncrypted"], true);
    assert_eq!(row["directUserId"], BOB);
    assert_eq!(row["name"], BOB);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn marking_a_direct_chat_keeps_what_only_the_server_knows() {
    let (app, account) = signed_in("direct-merge").await;
    let on_the_server =
        json!({ "@carol:localhost": ["!carol:localhost"], BOB: ["!old:localhost"] });
    app.server
        .state()
        .account_data
        .insert("m.direct".to_owned(), on_the_server);

    let room = direct(&account).await;

    let stored = app.server.state().account_data["m.direct"].clone();
    assert_eq!(
        stored,
        json!({ "@carol:localhost": ["!carol:localhost"], BOB: ["!old:localhost", room] })
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_second_request_finds_the_chat_before_sync_echoes_it() {
    let (app, account) = signed_in("direct-again").await;
    let first = direct(&account).await;
    members_on_server(&app, &first, BOB, "invite");

    let second = direct(&account).await;

    assert_eq!(first, second);
    assert_eq!(requests(&app, "/createRoom").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn requests_at_the_same_time_end_up_in_one_chat() {
    let (app, account) = signed_in("direct-concurrent").await;
    members_on_server(&app, CREATED, BOB, "invite");

    let (first, second) = tokio::join!(direct(&account), direct(&account));

    assert_eq!(first, second);
    assert_eq!(requests(&app, "/createRoom").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_chat_the_user_left_is_not_taken_up_again() {
    let (app, account) = signed_in("direct-left").await;
    sync_chat_with_bob(&app, "!left:localhost", "leave", 1).await;
    sync_direct_chats(&app, json!({ BOB: ["!left:localhost"] })).await;

    let room = direct(&account).await;

    assert_eq!(room, "!created1:localhost");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_most_recent_live_chat_is_taken() {
    let (app, account) = signed_in("direct-recent").await;
    sync_chat_with_bob(&app, "!older:localhost", "join", 1).await;
    sync_chat_with_bob(&app, "!newer:localhost", "invite", 2).await;
    sync_chat_with_bob(&app, "!gone:localhost", "leave", 3).await;
    let chats = ["!older:localhost", "!newer:localhost", "!gone:localhost"];
    sync_direct_chats(&app, json!({ BOB: chats })).await;

    let room = direct(&account).await;

    assert_eq!(room, "!newer:localhost");
    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_latest_event_counts_before_the_recency_stamp() {
    let (app, account) = signed_in("direct-latest-event").await;
    let mut talked = new_room(
        vec![member(ALICE, "join", None), member(BOB, "join", None)],
        false,
    );
    talked["timeline"] = json!([message("$talked", BOB)]);
    talked["bump_stamp"] = json!(1);
    app.sync_rooms(json!({ "!talked:localhost": talked })).await;
    sync_chat_with_bob(&app, "!stamped:localhost", "join", 9).await;
    let chats = ["!stamped:localhost", "!talked:localhost"];
    sync_direct_chats(&app, json!({ BOB: chats })).await;

    assert_eq!(direct(&account).await, "!talked:localhost");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_chat_invited_to_is_not_one_to_write_in() {
    let (app, account) = signed_in("direct-invited").await;
    let invite_state = json!({ "invite_state": [{
        "type": "m.room.member",
        "state_key": ALICE,
        "sender": BOB,
        "content": { "membership": "invite", "is_direct": true },
    }] });
    app.sync_rooms(json!({ "!invited:localhost": invite_state }))
        .await;
    sync_direct_chats(&app, json!({ BOB: ["!invited:localhost"] })).await;
    members_on_server(&app, "!invited:localhost", BOB, "join");

    assert_eq!(direct(&account).await, "!created1:localhost");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_server_settles_a_member_sync_did_not_bring() {
    let (app, account) = signed_in("direct-unknown-member").await;
    let entry = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ "!quiet:localhost": entry })).await;
    sync_direct_chats(&app, json!({ BOB: ["!quiet:localhost"] })).await;
    members_on_server(&app, "!quiet:localhost", BOB, "join");

    assert_eq!(direct(&account).await, "!quiet:localhost");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_the_server_does_not_know_is_gone() {
    let (app, account) = signed_in("direct-no-member").await;
    let entry = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ "!quiet:localhost": entry })).await;
    sync_direct_chats(&app, json!({ BOB: ["!quiet:localhost"] })).await;

    assert_eq!(direct(&account).await, "!created1:localhost");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_complete_member_list_needs_no_lookup() {
    let (app, account) = signed_in("direct-members-complete").await;
    let room = "!complete:localhost";
    let entry = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ room: entry })).await;
    sync_direct_chats(&app, json!({ BOB: [room] })).await;
    let Some(session) = account.session() else {
        panic!("no session");
    };
    let Ok(room_id) = RoomId::parse(room) else {
        panic!("not a room id");
    };
    let asked = session.rooms.members_asked(&room_id).await;
    let Ok(asked) = asked else {
        panic!("{asked:?}");
    };
    let stored = session
        .rooms
        .store_all_members(&room_id, asked.into(), Vec::new().into())
        .await;
    assert!(stored.is_ok());

    assert_eq!(direct(&account).await, "!created1:localhost");
    assert!(requests(&app, "/members").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ending_account_stops_waiting_for_the_members() {
    let (app, account) = signed_in("direct-members-ended").await;
    sync_chat_with_bob(&app, "!quiet:localhost", "join", 1).await;
    sync_direct_chats(&app, json!({ BOB: ["!quiet:localhost"] })).await;
    answer(&app, "/members", rate_limited(3_600_000));
    let session_ending = {
        let tasks = account.tasks().clone();
        let app = &app;
        async move {
            while requests(app, "/members").is_empty() {
                tokio::task::yield_now().await;
            }
            tasks.token().cancel();
        }
    };

    let (created, ()) = tokio::join!(create_direct_chat(&account, BOB), session_ending);

    let code = created.err().map(|error| error.code);
    assert_eq!(code, Some(ErrorCode::SessionEnded));
    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_partner_who_left_unseen_is_found_out_before_the_chat_is_taken() {
    let (app, account) = signed_in("direct-stale-join").await;
    sync_chat_with_bob(&app, "!stale:localhost", "join", 1).await;
    sync_direct_chats(&app, json!({ BOB: ["!stale:localhost"] })).await;
    members_on_server(&app, "!stale:localhost", BOB, "leave");

    assert_eq!(direct(&account).await, CREATED);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_partner_who_came_back_unseen_is_found_out_before_a_chat_is_created() {
    let (app, account) = signed_in("direct-stale-leave").await;
    sync_chat_with_bob(&app, "!stale:localhost", "leave", 1).await;
    sync_direct_chats(&app, json!({ BOB: ["!stale:localhost"] })).await;
    members_on_server(&app, "!stale:localhost", BOB, "join");

    assert_eq!(direct(&account).await, "!stale:localhost");
    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_chat_listed_under_two_people_is_a_chat_with_neither() {
    let (app, account) = signed_in("direct-two-targets").await;
    sync_chat_with_bob(&app, "!both:localhost", "join", 1).await;
    let chats = json!({ BOB: ["!both:localhost"], CAROL: ["!both:localhost"] });
    sync_direct_chats(&app, chats).await;
    members_on_server(&app, "!both:localhost", BOB, "join");

    assert_eq!(direct(&account).await, CREATED);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_chat_also_listed_under_an_email_address_is_not_a_chat_with_one() {
    let (app, account) = signed_in("direct-email-target").await;
    sync_chat_with_bob(&app, "!both:localhost", "join", 1).await;
    let chats = json!({ BOB: ["!both:localhost"], "carol@example.org": ["!both:localhost"] });
    sync_direct_chats(&app, chats).await;
    members_on_server(&app, "!both:localhost", BOB, "join");

    assert_eq!(direct(&account).await, CREATED);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_chat_with_one_person_is_open_while_another_is_being_marked() {
    let (app, account) = signed_in("direct-mark-independent").await;
    let carols = "!carol:localhost";
    let entry = new_room(
        vec![member(ALICE, "join", None), member(CAROL, "join", None)],
        false,
    );
    app.sync_rooms(json!({ carols: entry })).await;
    sync_direct_chats(&app, json!({ CAROL: [carols] })).await;
    members_on_server(&app, CREATED, BOB, "invite");
    let marking = app.server.requests.hold("/account_data/m.direct");
    let first = tokio::spawn({
        let account = account.clone();
        async move { direct(&account).await }
    });
    let second = tokio::spawn({
        let account = account.clone();
        async move { direct(&account).await }
    });
    marking.until_arrived().await;

    let carol = create_direct_chat(&account, CAROL).await;

    assert_eq!(carol.ok().as_deref(), Some(carols));
    marking.release();
    let (first, second) = (first.await, second.await);
    assert_eq!(first.ok().as_deref(), Some(CREATED));
    assert_eq!(second.ok().as_deref(), Some(CREATED));
    assert_eq!(requests(&app, "/createRoom").len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn marks_made_at_the_same_time_all_stay() {
    let (app, account) = signed_in("direct-mark-together").await;
    let marking = app.server.requests.hold("/account_data/m.direct");
    let bob = tokio::spawn({
        let account = account.clone();
        async move { create_direct_chat(&account, BOB).await }
    });
    let carol = tokio::spawn({
        let account = account.clone();
        async move { create_direct_chat(&account, CAROL).await }
    });
    marking.until_arrived().await;
    while requests(&app, "/createRoom").len() < 2 {
        tokio::task::yield_now().await;
    }

    marking.release();
    let (bob, carol) = (bob.await, carol.await);

    let (Ok(Ok(bob)), Ok(Ok(carol))) = (bob, carol) else {
        panic!("no direct chats");
    };
    let stored = app.server.state().account_data["m.direct"].clone();
    assert_eq!(stored, json!({ BOB: [bob], CAROL: [carol] }));
}

#[test]
fn a_lock_is_shared_while_in_use_and_forgotten_after() {
    let locks = DirectChatLocks::default();
    let bob = user_id!("@bob:localhost");
    let carol = user_id!("@carol:localhost");

    let in_use = locks.targets.of(bob);

    assert!(Arc::ptr_eq(&in_use, &locks.targets.of(bob)));
    assert!(!Arc::ptr_eq(&in_use, &locks.targets.of(carol)));
    drop(in_use);
    let _other = locks.targets.of(carol);
    assert_eq!(locks.targets.remembered(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_chat_sync_brought_first_still_turns_direct() {
    let (app, account) = signed_in("direct-sync-first").await;
    let room = "!raced:localhost";
    let entry = new_room(vec![member(ALICE, "join", None)], true);
    app.sync_rooms(json!({ room: entry })).await;
    answer(&app, "/createRoom", Route::ok(json!({ "room_id": room })));

    assert_eq!(direct(&account).await, room);

    assert_eq!(listed(&account, room)["isDirect"], true);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_member_lookup_creates_no_second_chat() {
    let (app, account) = signed_in("direct-lookup-failed").await;
    let entry = new_room(vec![member(ALICE, "join", None)], false);
    app.sync_rooms(json!({ "!quiet:localhost": entry })).await;
    sync_direct_chats(&app, json!({ BOB: ["!quiet:localhost"] })).await;
    answer(&app, "/members", server_error());

    assert!(create_direct_chat(&account, BOB).await.is_err());
    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_passing_server_failure_does_not_lose_the_mark() {
    let (app, account) = signed_in("direct-mark-retried").await;
    answer(&app, "/account_data/m.direct", server_error());
    answer(&app, "/account_data/m.direct", server_error());

    let room = direct(&account).await;

    assert_eq!(listed(&account, &room)["isDirect"], true);
    let stored = app.server.state().account_data["m.direct"].clone();
    assert_eq!(stored, json!({ BOB: [room] }));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_chat_that_can_not_be_marked_is_still_opened() {
    let (app, account) = signed_in("direct-mark-refused").await;
    let forbidden = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    answer(&app, "/account_data/m.direct", forbidden);

    let room = direct(&account).await;

    assert_eq!(listed(&account, &room)["isDirect"], false);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ending_account_stops_waiting_for_the_mark() {
    let (app, account) = signed_in("direct-mark-ended").await;
    for _ in 0..1000 {
        answer(&app, "/account_data/m.direct", server_error());
    }
    let session_ending = {
        let tasks = account.tasks().clone();
        async move {
            while requests(&app, "/account_data/m.direct").is_empty() {
                tokio::task::yield_now().await;
            }
            tasks.token().cancel();
        }
    };

    let (created, ()) = tokio::join!(create_direct_chat(&account, BOB), session_ending);

    assert!(created.is_ok(), "{created:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn nobody_chats_with_themselves() {
    let (app, account) = signed_in("direct-self").await;

    let code = create_direct_chat(&account, ALICE).await.err();

    assert_eq!(code.map(|error| error.code), Some(ErrorCode::Invalid));
    assert!(requests(&app, "/createRoom").is_empty());
}

async fn sync_space(app: &App, power_levels: Value) -> &'static str {
    let space = "!space:localhost";
    let levels = state_event("m.room.power_levels", "", power_levels);
    let entry = new_room(vec![member(ALICE, "join", None), levels], false);
    app.sync_rooms(json!({ space: entry })).await;
    space
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_of_a_space_links_both_ways() {
    let (app, account) = signed_in("create-in-space").await;
    let space = sync_space(&app, json!({ "users": { ALICE: 100 } })).await;
    let described = NewRoom {
        parent_space: Some(space.to_owned()),
        ..new_group("Child")
    };

    let created = create_room(&account, described).await;

    assert!(created.as_ref().is_ok_and(|room| room.added_to_space));
    let body = &requests(&app, "/createRoom")[0];
    let parent = &body["initial_state"][0];
    assert_eq!(parent["type"], "m.space.parent");
    assert_eq!(parent["state_key"], space);
    assert_eq!(parent["content"]["canonical"], true);
    assert_eq!(parent["content"]["via"], json!(["localhost"]));
    let child = &requests(&app, "/state/m.space.child")[0];
    assert_eq!(child["via"], json!(["localhost"]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_outside_a_space_of_too_little_power_is_not_created() {
    let (app, account) = signed_in("create-in-space-refused").await;
    let levels = json!({ "state_default": 50, "users_default": 0 });
    let space = sync_space(&app, levels).await;
    let described = NewRoom {
        parent_space: Some(space.to_owned()),
        ..new_group("Child")
    };

    let code = create_room(&account, described).await.err();

    assert_eq!(code.map(|error| error.code), Some(ErrorCode::Forbidden));
    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_space_the_user_is_not_in_takes_no_rooms() {
    let (app, account) = signed_in("create-in-unknown-space").await;
    let described = NewRoom {
        parent_space: Some("!elsewhere:localhost".to_owned()),
        ..new_group("Child")
    };

    let code = create_room(&account, described).await.err();

    assert_eq!(code.map(|error| error.code), Some(ErrorCode::Forbidden));
    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_space_the_user_left_takes_no_rooms() {
    let (app, account) = signed_in("create-in-left-space").await;
    let space = sync_space(&app, json!({ "users": { ALICE: 100 } })).await;
    let left = json!({ "required_state": [member(ALICE, "leave", None)], "timeline": [] });
    app.sync_rooms(json!({ space: left })).await;
    let described = NewRoom {
        parent_space: Some(space.to_owned()),
        ..new_group("Child")
    };

    let code = create_room(&account, described).await.err();

    assert_eq!(code.map(|error| error.code), Some(ErrorCode::Forbidden));
    assert!(requests(&app, "/createRoom").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_link_from_the_space_keeps_the_room() {
    let (app, account) = signed_in("create-in-space-unlinked").await;
    let space = sync_space(&app, json!({ "users": { ALICE: 100 } })).await;
    let forbidden = Route::with_status("403 Forbidden", json!({ "errcode": "M_FORBIDDEN" }));
    answer(&app, "/state/m.space.child", forbidden);
    let described = NewRoom {
        parent_space: Some(space.to_owned()),
        ..new_group("Child")
    };

    let created = create_room(&account, described).await;

    let Ok(created) = created else {
        panic!("no room: {created:?}");
    };
    assert!(!created.added_to_space);
    assert_eq!(listed(&account, &created.room_id)["name"], "Child");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_passing_server_failure_does_not_lose_the_link() {
    let (app, account) = signed_in("create-in-space-retried").await;
    let space = sync_space(&app, json!({ "users": { ALICE: 100 } })).await;
    answer(&app, "/state/m.space.child", server_error());
    let described = NewRoom {
        parent_space: Some(space.to_owned()),
        ..new_group("Child")
    };

    let created = create_room(&account, described).await;

    assert!(created.is_ok_and(|room| room.added_to_space));
    assert_eq!(requests(&app, "/state/m.space.child").len(), 2);
}

#[test]
fn alias_localpart_accepts_full_addresses() {
    assert_eq!(
        alias_localpart("#book-club:localhost"),
        Some("book-club".to_owned())
    );
    assert_eq!(alias_localpart(" book-club "), Some("book-club".to_owned()));
    assert_eq!(alias_localpart("#"), None);
    assert_eq!(alias_localpart("  "), None);
}

fn room_versions(default: &str) -> Route {
    Route::ok(json!({
        "capabilities": {
            "m.room_versions": {
                "default": default,
                "available": { "10": "stable", "11": "stable", "12": "stable" },
            },
        },
    }))
}

fn call_membership_levels(body: &Value) -> (Value, Value) {
    let events = &body["power_level_content_override"]["events"];
    (
        events["m.call.member"].clone(),
        events["org.matrix.msc3401.call.member"].clone(),
    )
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn every_new_room_lets_its_members_write_call_memberships() {
    let (app, account) = signed_in("create-call-levels").await;
    answer(&app, "/capabilities", room_versions("11"));
    let public = NewRoom {
        access: NewRoomAccessData {
            join_rule: JoinRuleData::Public,
            publish_in_directory: false,
        },
        ..new_group("Open")
    };

    assert!(create_room(&account, new_group("Private")).await.is_ok());
    assert!(create_room(&account, public).await.is_ok());
    assert!(create_direct_chat(&account, BOB).await.is_ok());

    let created = requests(&app, "/createRoom");
    assert_eq!(created.len(), 3);
    for body in &created {
        assert_eq!(call_membership_levels(body), (json!(0), json!(0)));
        let events = &body["power_level_content_override"]["events"];
        assert_eq!(events["m.room.power_levels"], 100, "{body}");
        assert_eq!(events["m.room.name"], 50);
        assert_eq!(events["m.room.tombstone"], 100);
        assert_eq!(
            body["power_level_content_override"]
                .as_object()
                .map(|o| o.len()),
            Some(1),
            "nothing but the event levels is overridden"
        );
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn where_room_creators_outrank_admins_only_they_may_upgrade_a_new_room() {
    let (app, account) = signed_in("create-call-levels-v12").await;
    answer(&app, "/capabilities", room_versions("12"));

    assert!(create_room(&account, new_group("Private")).await.is_ok());

    let body = &requests(&app, "/createRoom")[0];
    assert_eq!(
        body["power_level_content_override"]["events"]["m.room.tombstone"],
        150
    );
    assert_eq!(call_membership_levels(body), (json!(0), json!(0)));
}
