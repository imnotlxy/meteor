use super::*;
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::testing::App;
use meteor_dto::ChatMessageData;
use meteor_net::testing::Route;
use serde_json::{Value, json};

const ROOM: &str = "!club:example.org";

async fn signed_in(test: &str) -> (App, Arc<Account>) {
    let app = App::start(test).await;
    let account = app.login("alice").await;
    (app, account)
}

fn answer(app: &App, text: &'static str, route: Route) {
    app.server.state().failures.push((text, route));
}

fn requests(app: &App, text: &str) -> usize {
    let state = app.server.state();
    let lines = state.requests.iter().map(|(line, _)| line);
    lines.filter(|line| line.contains(text)).count()
}

fn summary(world_readable: bool, extra: Value) -> Route {
    let mut summary = json!({
        "room_id": ROOM,
        "name": "Book Club",
        "topic": "Books, mostly",
        "num_joined_members": 7,
        "world_readable": world_readable,
        "guest_can_join": false,
        "join_rule": "public",
    });
    if let (Some(summary), Some(extra)) = (summary.as_object_mut(), extra.as_object()) {
        summary.extend(extra.clone());
    }
    Route::ok(summary)
}

fn event(id: &str, sender: &str, ts: u64, event_type: &str, content: Value) -> Value {
    json!({
        "event_id": id,
        "room_id": ROOM,
        "sender": sender,
        "origin_server_ts": ts,
        "type": event_type,
        "content": content,
    })
}

fn text(id: &str, sender: &str, ts: u64, body: &str) -> Value {
    event(
        id,
        sender,
        ts,
        "m.room.message",
        json!({ "msgtype": "m.text", "body": body }),
    )
}

fn member(user: &str, name: &str) -> Value {
    json!({
        "event_id": format!("$member-{name}"),
        "room_id": ROOM,
        "sender": user,
        "state_key": user,
        "origin_server_ts": 1,
        "type": "m.room.member",
        "content": { "membership": "join", "displayname": name, "avatar_url": "mxc://example.org/a" },
    })
}

fn raws<T>(events: &[Value]) -> Vec<Raw<T>> {
    events
        .iter()
        .map(|event| match Raw::new(event) {
            Ok(raw) => raw.cast_unchecked(),
            Err(error) => panic!("{error}"),
        })
        .collect()
}

fn bodies(messages: &[ChatMessageData]) -> Vec<&str> {
    messages
        .iter()
        .map(|message| message.body.as_str())
        .collect()
}

fn user(id: &str) -> OwnedUserId {
    match UserId::parse(id) {
        Ok(user) => user,
        Err(error) => panic!("{error}"),
    }
}

#[test]
fn a_page_read_backwards_shows_oldest_first_as_the_timeline_would() {
    let newest_first = [
        event(
            "$edit",
            BOB,
            40,
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "* hello there",
                "m.new_content": { "msgtype": "m.text", "body": "hello there" },
                "m.relates_to": { "rel_type": "m.replace", "event_id": "$hello" },
            }),
        ),
        event(
            "$in-thread",
            BOB,
            30,
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "a thread reply",
                "m.relates_to": { "rel_type": "m.thread", "event_id": "$hello" },
            }),
        ),
        text("$second", ALICE, 20, "second"),
        text("$hello", BOB, 10, "hello"),
    ];

    let messages = history_messages(
        &user(ALICE),
        &BTreeSet::new(),
        &raws(&newest_first),
        &raws(&[member(BOB, "Bob")]),
    );

    assert_eq!(bodies(&messages), ["hello there", "second"]);
    assert!(messages[0].is_edited);
    assert_eq!(messages[0].sender_name, "Bob");
    assert_eq!(
        messages[0].sender_avatar_url.as_deref(),
        Some("mxc://example.org/a")
    );
    assert!(messages[1].is_me);
    assert!(
        messages
            .iter()
            .all(|message| !message.can_delete && !message.can_edit)
    );
}

#[test]
fn what_ignored_users_sent_stays_out_of_a_preview() {
    let newest_first = [
        text("$two", BOB, 20, "from bob"),
        text("$one", ALICE, 10, "mine"),
    ];
    let ignored = BTreeSet::from([user(BOB)]);

    let messages = history_messages(&user(ALICE), &ignored, &raws(&newest_first), &[]);

    assert_eq!(bodies(&messages), ["mine"]);
}

#[test]
fn a_reply_quotes_what_the_page_holds_and_nothing_older() {
    let reply = |id: &str, target: &str| {
        event(
            id,
            BOB,
            30,
            "m.room.message",
            json!({
                "msgtype": "m.text",
                "body": "reply",
                "m.relates_to": { "m.in_reply_to": { "event_id": target } },
            }),
        )
    };
    let newest_first = [
        reply("$old-reply", "$gone"),
        reply("$reply", "$hello"),
        text("$hello", ALICE, 10, "hello"),
    ];

    let messages = history_messages(&user(ALICE), &BTreeSet::new(), &raws(&newest_first), &[]);

    assert!(matches!(
        messages[1].reply_details,
        Some(ChatReplyDetailsData::Ready { .. })
    ));
    assert!(matches!(
        messages[2].reply_details,
        Some(ChatReplyDetailsData::Error)
    ));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_world_readable_room_previews_its_recent_history() {
    let (app, account) = signed_in("a_world_readable_room_previews_its_recent_history").await;
    answer(&app, "/summary", summary(true, json!({})));
    let page = json!({
        "start": "s2",
        "end": "s1",
        "chunk": [text("$two", BOB, 20, "two"), text("$one", BOB, 10, "one")],
        "state": [member(BOB, "Bob")],
    });
    answer(&app, "/messages", Route::ok(page));

    let preview = match preview_room(&account, "#club:example.org", &[]).await {
        Ok(preview) => preview,
        Err(error) => panic!("{error:?}"),
    };

    assert_eq!(preview.topic.as_deref(), Some("Books, mostly"));
    assert_eq!(preview.joined_members, Some(7));
    let history = preview.history.unwrap_or_default();
    assert_eq!(bodies(&history), ["one", "two"]);
    assert_eq!(history[0].sender_name, "Bob");
    let state = app.server.state();
    let messages = state
        .requests
        .iter()
        .find(|(line, _)| line.contains("/messages"));
    let Some((line, _)) = messages else {
        panic!("no /messages request");
    };
    assert!(line.contains("/rooms/!club:example.org/messages"), "{line}");
    assert!(line.contains("lazy_load_members"), "{line}");
    assert!(line.contains("dir=b"), "{line}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_is_not_world_readable_shows_no_history_and_is_not_asked_for_it() {
    let (app, account) = signed_in("a_room_that_is_not_world_readable_shows_no_history").await;
    answer(&app, "/summary", summary(false, json!({})));

    let preview = preview_room(&account, ROOM, &[]).await;

    assert!(
        preview.is_ok_and(|preview| preview.history.is_none()
            && preview.topic.as_deref() == Some("Books, mostly"))
    );
    assert_eq!(requests(&app, "/messages"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_encrypted_room_shows_no_history_even_when_world_readable() {
    let (app, account) = signed_in("an_encrypted_room_shows_no_history").await;
    let encrypted = json!({ "encryption": "m.megolm.v1.aes-sha2" });
    answer(&app, "/summary", summary(true, encrypted));

    let preview = preview_room(&account, ROOM, &[]).await;

    assert!(preview.is_ok_and(|preview| preview.history.is_none()));
    assert_eq!(requests(&app, "/messages"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_without_summaries_previews_nothing_without_failing() {
    let (app, account) = signed_in("a_server_without_summaries_previews_nothing").await;

    let preview = preview_room(&account, ROOM, &[]).await;

    assert!(preview.is_ok_and(|preview| preview.history.is_none()
        && preview.topic.is_none()
        && preview.joined_members.is_none()));
    assert_eq!(requests(&app, "/summary"), 1);
    assert_eq!(requests(&app, "/messages"), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_history_the_server_refuses_is_left_out_without_failing() {
    let (app, account) = signed_in("a_history_the_server_refuses_is_left_out").await;
    for (status, errcode) in [
        ("403 Forbidden", "M_FORBIDDEN"),
        ("404 Not Found", "M_UNRECOGNIZED"),
    ] {
        answer(&app, "/summary", summary(true, json!({})));
        let refusal = json!({ "errcode": errcode, "error": "no" });
        answer(&app, "/messages", Route::with_status(status, refusal));

        let preview = preview_room(&account, ROOM, &[]).await;

        assert!(
            preview.is_ok_and(|preview| preview.history.is_none() && preview.topic.is_some()),
            "{errcode}"
        );
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_lost_connection_is_a_failure_rather_than_a_room_without_history() {
    let (app, account) = signed_in("a_lost_connection_is_a_failure").await;
    answer(&app, "/summary", summary(true, json!({})));
    answer(&app, "/messages", Route::hang_up());

    let preview = preview_room(&account, ROOM, &[]).await;

    assert_eq!(
        preview.map(|_| ()).map_err(|error| error.code),
        Err(ErrorCode::Network)
    );
}

#[test]
fn only_a_server_answer_that_refuses_counts_as_a_refusal() {
    assert!(!is_refusal(&NetError::NotSignedIn));
}
