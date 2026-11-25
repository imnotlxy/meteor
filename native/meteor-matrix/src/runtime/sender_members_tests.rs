use crate::accounts::Account;
use crate::crypto::{
    pause,
    test_server::{ALICE, BOB},
};
use crate::runtime::testing::{App, SessionEnder, member, new_room};
use crate::runtime::{MatrixRuntime, Session};
use meteor_net::testing::Route;
use serde_json::{Value, json};
use std::sync::Arc;

const ROOM: &str = "!room:localhost";
const OTHER_ROOM: &str = "!other:localhost";
const SETTLED: &str = "rooms.sender.settled";
const CAROL: &str = "@carol:localhost";
const DAVE: &str = "@dave:localhost";
const MEMBER_LOOKUP: &str = "/state/m.room.member/";

fn message(id: &str, sender: &str) -> Value {
    json!({
        "type": "m.room.message",
        "event_id": id,
        "sender": sender,
        "origin_server_ts": 5,
        "content": { "msgtype": "m.text", "body": "hello" },
    })
}

/// A room listed by a server that takes `$LAZY` for a state key: the latest
/// message without its sender's member event.
fn listed_with(timeline: Vec<Value>) -> Value {
    let mut room = new_room(vec![member(ALICE, "join", None)], false);
    room["timeline"] = json!(timeline);
    room
}

fn on_server(app: &App, user: &str, name: &str) {
    on_server_in(app, ROOM, user, name);
}

fn on_server_in(app: &App, room: &str, user: &str, name: &str) {
    let key = (room.to_owned(), "m.room.member".to_owned(), user.to_owned());
    let content = json!({ "membership": "join", "displayname": name });
    app.server.state().room_state.insert(key, content);
}

fn lookups_of(app: &App, user: &str) -> Vec<String> {
    let encoded = user.replace('@', "%40").replace(':', "%3A");
    let state = app.server.state();
    let lines = state.requests.iter().map(|(line, _)| line);
    lines
        .filter(|line| line.contains(MEMBER_LOOKUP))
        .filter(|line| line.contains(user) || line.contains(&encoded))
        .cloned()
        .collect()
}

async fn until_named(app: &App, room: &str, name: &str) {
    app.heard
        .until(|heard| {
            let rows = heard.iter().flat_map(|heard| match heard.name {
                "room_list" => heard.data.as_array().cloned().unwrap_or_default(),
                "room_summary" => vec![heard.data.clone()],
                _ => Vec::new(),
            });
            rows.filter(|row| row["id"] == room)
                .any(|row| row["lastMessage"]["senderName"] == name)
        })
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sender_without_a_member_event_is_named_from_the_server() {
    let app = App::start("sender-looked-up").await;
    app.login("alice").await;
    on_server(&app, BOB, "Builder");

    app.sync_rooms(json!({ ROOM: listed_with(vec![message("$a", BOB)]) }))
        .await;

    until_named(&app, ROOM, "Builder").await;
    let lookups = lookups_of(&app, BOB);
    assert_eq!(lookups.len(), 1, "{lookups:?}");
    assert!(lookups[0].contains("format=event"), "{lookups:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn each_sender_is_looked_up_once() {
    let app = App::start("sender-looked-up-once").await;
    app.login("alice").await;
    on_server(&app, BOB, "Builder");
    app.sync_rooms(json!({ ROOM: listed_with(vec![message("$a", BOB)]) }))
        .await;
    until_named(&app, ROOM, "Builder").await;

    // Carol has no member event the server shows, and Dave's comes along.
    let update = |timeline| json!({ ROOM: { "required_state": [], "timeline": timeline } });
    app.sync_rooms(update(vec![message("$b", BOB), message("$c", CAROL)]))
        .await;
    app.sync_rooms(update(vec![message("$d", CAROL)])).await;
    let dave = member(DAVE, "join", Some("Diver"));
    app.sync_rooms(
        json!({ ROOM: { "required_state": [dave], "timeline": [message("$e", DAVE)] } }),
    )
    .await;
    on_server(&app, "@erin:localhost", "Erin");
    app.sync_rooms(update(vec![message("$f", "@erin:localhost")]))
        .await;
    until_named(&app, ROOM, "Erin").await;

    assert_eq!(lookups_of(&app, BOB).len(), 1);
    assert_eq!(lookups_of(&app, CAROL).len(), 1);
    assert_eq!(lookups_of(&app, DAVE).len(), 0);
    assert_eq!(lookups_of(&app, ALICE).len(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn looking_up_a_sender_leaves_the_members_incomplete() {
    let app = App::start("sender-lookup-incomplete").await;
    let account = app.login("alice").await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    on_server(&app, BOB, "Builder");
    app.sync_rooms(json!({ ROOM: listed_with(vec![message("$a", BOB)]) }))
        .await;
    until_named(&app, ROOM, "Builder").await;

    let complete = session
        .rooms
        .members_complete(ruma::room_id!("!room:localhost"))
        .await;
    assert!(matches!(complete, Ok(false)), "{complete:?}");
}

fn session_of(account: &Account) -> Arc<Session> {
    match account.session() {
        Some(session) => session,
        None => panic!("the account has no session"),
    }
}

fn lookup_of(user: &str) -> String {
    format!("{MEMBER_LOOKUP}{user}")
}

async fn stored_name(session: &Session, room: &str, user: &str) -> Option<String> {
    let room_id = ruma::OwnedRoomId::try_from(room).ok()?;
    let user_id = ruma::OwnedUserId::try_from(user).ok()?;
    let member = session
        .store
        .read(move |tx| tx.member(&room_id, &user_id))
        .await;
    match member {
        Ok(member) => member.and_then(|member| member.display_name),
        Err(error) => panic!("reading the member failed: {error}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_without_an_answer_holds_up_none_after_it() {
    let app = App::start("sender-lookup-held").await;
    app.login("alice").await;
    on_server(&app, BOB, "Builder");
    on_server_in(&app, OTHER_ROOM, CAROL, "Caroline");
    let held = app.server.requests.hold(&lookup_of(BOB));
    app.sync_rooms(json!({ ROOM: listed_with(vec![message("$a", BOB)]) }))
        .await;
    held.until_arrived().await;

    app.sync_rooms(json!({ OTHER_ROOM: listed_with(vec![message("$b", CAROL)]) }))
        .await;

    until_named(&app, OTHER_ROOM, "Caroline").await;
    held.release();
    until_named(&app, ROOM, "Builder").await;
}

/// Has the next lookup of Bob fail, and waits for it once `timeline` is
/// synced into the room.
async fn bob_looked_up_in_vain(app: &App, timeline: Vec<Value>) {
    let failing = Route::with_status(
        "502 Bad Gateway",
        json!({ "errcode": "M_UNKNOWN", "error": "down" }),
    );
    app.server
        .state()
        .failures
        .push(("/m.room.member/@bob", failing));
    let settled = pause::arm_of(SETTLED, BOB.to_owned());
    app.sync_rooms(json!({ ROOM: listed_with(timeline) })).await;
    settled.until_arrived().await;
    settled.release();
    assert_eq!(lookups_of(app, BOB).len(), 1);
}

async fn rooms_connection_back_after_failing(app: &App, account: &Account) {
    let rooms_down = Route::with_status(
        "500 Internal Server Error",
        json!({ "errcode": "M_UNKNOWN", "error": "down" }),
    );
    let rooms_connection = r#""conn_id":"room-list""#.to_owned();
    app.server
        .state()
        .outages
        .push((rooms_connection, rooms_down));
    app.heard
        .until_sync_state(|state| state["state"] == "connecting")
        .await;
    app.server.state().outages.clear();
    session_of(account).sync.retry_now();
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_the_server_failed_goes_out_again_once_sync_is_back() {
    let app = App::start("sender-lookup-failed").await;
    let account = app.login("alice").await;
    on_server(&app, BOB, "Builder");
    on_server_in(&app, OTHER_ROOM, CAROL, "Caroline");
    bob_looked_up_in_vain(&app, vec![message("$a", BOB)]).await;

    app.sync_rooms(json!({ OTHER_ROOM: listed_with(vec![message("$b", CAROL)]) }))
        .await;
    until_named(&app, OTHER_ROOM, "Caroline").await;
    assert_eq!(lookups_of(&app, BOB).len(), 1);

    rooms_connection_back_after_failing(&app, &account).await;
    until_named(&app, ROOM, "Builder").await;
    assert_eq!(lookups_of(&app, BOB).len(), 2);
}

/// Bob wrote before the latest message, which the room shows, so only the
/// failed lookup itself says that he is to be asked about again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_lookup_of_someone_the_row_does_not_show_goes_out_again() {
    let app = App::start("sender-lookup-failed-unshown").await;
    let account = app.login("alice").await;
    on_server(&app, BOB, "Builder");
    let timeline = vec![message("$a", BOB), message("$b", ALICE)];
    bob_looked_up_in_vain(&app, timeline).await;

    let settled = pause::arm_of(SETTLED, BOB.to_owned());
    rooms_connection_back_after_failing(&app, &account).await;
    settled.until_arrived().await;
    settled.release();

    let session = session_of(&account);
    let name = stored_name(&session, ROOM, BOB).await;
    assert_eq!(name.as_deref(), Some("Builder"));
    assert_eq!(lookups_of(&app, BOB).len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_sync_brought_after_the_lookup_went_out_stays() {
    let app = App::start("sender-lookup-overtaken").await;
    let account = app.login("alice").await;
    on_server(&app, BOB, "Builder");
    let held = app.server.requests.hold(&lookup_of(BOB));
    let settled = pause::arm_of(SETTLED, BOB.to_owned());
    app.sync_rooms(json!({ ROOM: listed_with(vec![message("$a", BOB)]) }))
        .await;
    held.until_arrived().await;

    let renamed = member(BOB, "join", Some("Bob Renamed"));
    app.sync_rooms(json!({ ROOM: { "required_state": [renamed], "timeline": [] } }))
        .await;
    held.release();
    settled.until_arrived().await;
    settled.release();

    let session = session_of(&account);
    let name = stored_name(&session, ROOM, BOB).await;
    assert_eq!(name.as_deref(), Some("Bob Renamed"));
}

/// As for whoever had the rooms stored by a build that looked up no one.
#[tokio::test(crate = "crate::testing::scoped")]
async fn rows_stored_without_their_senders_member_are_named_after_a_restart() {
    let app = App::start("sender-lookup-restart").await;
    app.login("alice").await;
    let settled = pause::arm_of(SETTLED, BOB.to_owned());
    app.sync_rooms(json!({ ROOM: listed_with(vec![message("$a", BOB)]) }))
        .await;
    settled.until_arrived().await;
    settled.release();
    let (server, dir) = app.stop().await;

    let key = (ROOM.to_owned(), "m.room.member".to_owned(), BOB.to_owned());
    let content = json!({ "membership": "join", "displayname": "Builder" });
    server.state().room_state.insert(key, content);
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;

    until_named(&app, ROOM, "Builder").await;
    assert_eq!(lookups_of(&app, BOB).len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lookup_waiting_its_turn_is_dropped_once_the_member_is_stored() {
    let app = App::start("sender-lookup-overtaken-in-queue").await;
    app.login("alice").await;
    let ahead = [
        "@a1:localhost",
        "@a2:localhost",
        "@a3:localhost",
        "@a4:localhost",
    ];
    let held: Vec<_> = ahead
        .iter()
        .map(|user| app.server.requests.hold(&lookup_of(user)))
        .collect();
    let mut timeline: Vec<_> = ahead
        .iter()
        .map(|user| message(&format!("$from-{user}"), user))
        .collect();
    timeline.push(message("$e", DAVE));
    app.sync_rooms(json!({ ROOM: listed_with(timeline) })).await;
    for held in &held {
        held.until_arrived().await;
    }

    let dave = member(DAVE, "join", Some("Diver"));
    app.sync_rooms(json!({ ROOM: { "required_state": [dave], "timeline": [] } }))
        .await;
    let settled = pause::arm_of(SETTLED, DAVE.to_owned());
    for held in &held {
        held.release();
    }
    settled.until_arrived().await;
    settled.release();

    assert_eq!(lookups_of(&app, DAVE).len(), 0);
}
