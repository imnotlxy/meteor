//! The index of a running account, with the store and the timelines as its
//! source: what a search finds whichever way a message got here, and in
//! whichever order what became of it arrived.

use super::decryption::{ROOM_KEY, backup_on_server, open_backup};
use super::{Chat, ROOM, Writer, event, focused_on, must, room, text, thread_of};
use crate::accounts::{PasswordLogin, SyncPolicy};
use crate::crypto::KeyRequest;
use crate::crypto::test_server::{ALICE, BOB, TestServer};
use crate::runtime::testing::{App, member, new_room, state_event};
use crate::search::{IndexSource, MessageSearchRequest, MessageState};
use crate::timelines::TimelineTarget;
use meteor_dto::{MessageSearchFilterData, MessageSearchPage};
use meteor_net::testing::{HeldAnswers, Route};
use ruma::{OwnedEventId, serde::Raw};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

const CAROL: &str = "@carol:localhost";

fn request(query: &str) -> MessageSearchRequest {
    MessageSearchRequest {
        room_id: ROOM.to_owned(),
        query: query.to_owned(),
        filter: MessageSearchFilterData::default(),
        anchor_message_id: None,
        limit: 50,
        search_backwards_limit: 100,
        use_server_search: false,
        use_local_index: true,
        server_next_batch: None,
    }
}

async fn page_of(chat: &Chat, query: &str) -> MessageSearchPage {
    must(chat.session.search_messages(request(query)).await)
}

/// What the index finds, as it reads now.
async fn found(chat: &Chat, query: &str) -> Vec<String> {
    let page = page_of(chat, query).await;
    assert!(page.searched_index);
    page.messages
        .into_iter()
        .map(|message| message.body)
        .collect()
}

async fn until_found(chat: &Chat, query: &str, wanted: &[&str]) {
    while found(chat, query).await != wanted {
        tokio::task::yield_now().await;
    }
}

fn by(sender: &str, id: &str, body: &str, ts: u64) -> Value {
    event(id, sender, ts, json!({ "msgtype": "m.text", "body": body }))
}

fn edit_of(target: &str, id: &str, body: &str, ts: u64) -> Value {
    edit_by(BOB, target, id, body, ts)
}

fn edit_by(sender: &str, target: &str, id: &str, body: &str, ts: u64) -> Value {
    let mut edit = by(sender, id, &format!("* {body}"), ts);
    edit["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": body });
    edit["content"]["m.relates_to"] = json!({ "rel_type": "m.replace", "event_id": target });
    edit
}

fn redaction_of(target: &str, id: &str, ts: u64) -> Value {
    json!({
        "type": "m.room.redaction",
        "event_id": id,
        "sender": BOB,
        "origin_server_ts": ts,
        "redacts": target,
        "content": { "redacts": target },
    })
}

async fn ignore(chat: &Chat, users: &[&str]) {
    let ignored: serde_json::Map<String, Value> = users
        .iter()
        .map(|user| ((*user).to_owned(), json!({})))
        .collect();
    let list = json!({
        "type": "m.ignored_user_list",
        "content": { "ignored_users": ignored },
    });
    chat.app
        .sync_response(json!({}), json!({ "account_data": { "global": [list] } }))
        .await;
}

fn page(events: Vec<Value>, end: Option<&str>) -> Route {
    Route::ok(json!({ "chunk": events, "start": "start", "end": end }))
}

/// Alice, in no room yet.
async fn signed_in(name: &str) -> Chat {
    let app = App::start(name).await;
    let account = app.login("alice").await;
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    Chat {
        app,
        account,
        session,
    }
}

/// Lets Alice into an encrypted room whose history before `$latest` is out
/// on the server: the backfill has that to go on from the very start.
async fn join_with_gap(chat: &Chat) {
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    let mut joined = new_room(members, true);
    joined["timeline"] = json!([text("$latest", "latest message", 1_000)]);
    joined["prev_batch"] = json!("t1");
    joined["limited"] = json!(true);
    chat.app.sync_rooms(json!({ ROOM: joined })).await;
}

/// A room whose history the server hands out from `t1`, a page for each
/// entry, newest first, with the tokens going on from there.
async fn with_history(name: &str, pages: Vec<Vec<Value>>) -> Chat {
    let chat = signed_in(name).await;
    answer_history(&chat, pages);
    join_with_gap(&chat).await;
    chat
}

fn answer_history(chat: &Chat, pages: Vec<Vec<Value>>) {
    chat.answer(move |line, _| {
        if !line.contains("/messages") {
            return None;
        }
        let (at, events) = pages
            .iter()
            .enumerate()
            .find(|(at, _)| line.contains(&format!("from=t{}", at + 1)))?;
        let more = at + 1 < pages.len();
        let next = format!("t{}", at + 2);
        Some(page(events.clone(), more.then_some(next.as_str())))
    });
}

async fn until_history_complete(chat: &Chat) {
    chat.app
        .heard
        .until(|heard| {
            heard.iter().any(|heard| {
                heard.name == "search_index_coverage"
                    && heard.data["roomId"] == ROOM
                    && heard.data["historyComplete"] == true
            })
        })
        .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn indexes_the_messages_of_a_room_once_caught_up() {
    let chat = Chat::start("index-caught-up", true).await;
    chat.say(vec![
        text("$a", "first message", 1),
        text("$b", "second one", 2),
    ])
    .await;

    assert_eq!(found(&chat, "message").await, ["first message"]);
    assert_eq!(found(&chat, "second").await, ["second one"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_that_is_not_encrypted_has_no_index_to_answer() {
    let chat = Chat::start("index-plain-room", false).await;
    let create = state_event("m.room.create", "", json!({ "room_version": "11" }));
    chat.deliver(json!({ "required_state": [create] })).await;
    chat.say(vec![text("$a", "first message", 1)]).await;

    let page = page_of(&chat, "message").await;

    assert!(!page.searched_index);
    assert_eq!(page.messages.len(), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn notices_emotes_and_file_names_are_found() {
    let chat = Chat::start("index-kinds", true).await;
    let mut notice = text("$notice", "bot notice", 1);
    notice["content"]["msgtype"] = json!("m.notice");
    let mut emote = text("$emote", "waves hello", 2);
    emote["content"]["msgtype"] = json!("m.emote");
    let mut file = text("$file", "see the caption", 3);
    file["content"] = json!({
        "msgtype": "m.file",
        "body": "see the caption",
        "filename": "budget.xlsx",
        "url": "mxc://example.org/file",
    });
    chat.say(vec![notice, emote, file]).await;

    assert_eq!(found(&chat, "notice").await, ["bot notice"]);
    assert_eq!(found(&chat, "waves").await, ["waves hello"]);
    assert_eq!(found(&chat, "caption").await, ["see the caption"]);
    assert_eq!(found(&chat, "budget").await, ["see the caption"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_replaces_the_text_of_its_message() {
    let chat = Chat::start("index-edit", true).await;
    chat.say(vec![
        text("$a", "first draft", 1),
        edit_of("$a", "$edit", "final wording", 2),
    ])
    .await;

    assert!(found(&chat, "draft").await.is_empty());
    assert_eq!(found(&chat, "wording").await, ["final wording"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_by_someone_else_changes_nothing() {
    let chat = Chat::start("index-forged-edit", true).await;
    chat.say(vec![
        text("$a", "honest words", 1),
        edit_by(CAROL, "$a", "$forged", "forged words", 2),
    ])
    .await;

    assert_eq!(found(&chat, "honest").await, ["honest words"]);
    assert!(found(&chat, "forged").await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_takes_the_message_out() {
    let chat = Chat::start("index-redaction", true).await;
    chat.say(vec![text("$a", "regrettable words", 1)]).await;
    assert_eq!(found(&chat, "regrettable").await, ["regrettable words"]);

    chat.say(vec![redaction_of("$a", "$r", 2)]).await;

    assert!(found(&chat, "regrettable").await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn redacting_the_newest_edit_brings_back_the_one_before() {
    let chat = Chat::start("index-redact-newest", true).await;
    chat.say(vec![
        text("$a", "original wording", 1),
        edit_of("$a", "$first", "better wording", 2),
        edit_of("$a", "$second", "regretted wording", 3),
    ])
    .await;
    assert_eq!(found(&chat, "regretted").await, ["regretted wording"]);

    chat.say(vec![redaction_of("$second", "$r", 4)]).await;

    assert!(found(&chat, "regretted").await.is_empty());
    assert_eq!(found(&chat, "better").await, ["better wording"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn redacting_the_only_edit_brings_back_the_original() {
    let chat = Chat::start("index-redact-only", true).await;
    chat.say(vec![
        text("$a", "original wording", 1),
        edit_of("$a", "$edit", "regretted wording", 2),
    ])
    .await;
    assert_eq!(found(&chat, "regretted").await, ["regretted wording"]);

    chat.say(vec![redaction_of("$edit", "$r", 3)]).await;

    assert!(found(&chat, "regretted").await.is_empty());
    assert_eq!(found(&chat, "original").await, ["original wording"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_reply_in_a_thread_is_found_by_its_own_words_only() {
    let chat = Chat::start("index-thread-reply", true).await;
    let mut reply = text(
        "$reply",
        "> <@carol:localhost> quoted remark\n\nmy answer",
        2,
    );
    reply["content"]["m.relates_to"] = json!({
        "rel_type": "m.thread",
        "event_id": "$root",
        "is_falling_back": false,
        "m.in_reply_to": { "event_id": "$root" },
    });
    chat.say(vec![text("$root", "the root", 1), reply]).await;

    assert_eq!(found(&chat, "answer").await.len(), 1);
    assert!(found(&chat, "remark").await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_ignored_is_not_found_until_they_no_longer_are() {
    let chat = Chat::start("index-ignored", true).await;
    chat.say(vec![
        by(CAROL, "$a", "the shared word", 1),
        text("$b", "the shared word again", 2),
    ])
    .await;
    assert_eq!(found(&chat, "shared").await.len(), 2);

    ignore(&chat, &[CAROL]).await;
    assert_eq!(found(&chat, "shared").await, ["the shared word again"]);

    ignore(&chat, &[]).await;
    assert_eq!(found(&chat, "shared").await.len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_is_found_once_its_key_arrives() {
    let chat = Chat::start("index-late-key", true).await;
    let bob = Writer::new(&chat).await;
    chat.app.server.state().to_device_limit = Some(0);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({ "msgtype": "m.text", "body": "secret words" });
    let (event, _) = bob.encrypted("$a", content, 1).await;
    chat.say(vec![event]).await;
    assert!(found(&chat, "secret").await.is_empty());

    chat.app.server.state().to_device_limit = None;

    until_found(&chat, "secret", &["secret words"]).await;
}

/// The events the store holds in the timeline's order, oldest first.
async fn in_order(chat: &Chat) -> Vec<String> {
    let held = chat.session.store.read(|tx| {
        let mut held = Vec::new();
        let mut chunk = tx.last_chunk(room())?;
        while let Some(row) = chunk {
            let events = tx.chunk_events_newest_first(room(), row.chunk_id, None, u32::MAX)?;
            held.extend(
                events
                    .into_iter()
                    .map(|(_, event)| event.event_id.to_string()),
            );
            chunk = match row.prev {
                Some(prev) => tx.chunk(room(), prev)?,
                None => None,
            };
        }
        held.reverse();
        Ok(held)
    });
    must(held.await)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn history_this_device_never_saw_is_found_and_takes_its_place_out_of_view() {
    let chat = with_history(
        "index-history",
        vec![
            vec![text("$p0", "newer page", 30)],
            vec![text("$p1", "older page", 20)],
        ],
    )
    .await;
    let target = chat.open().await;

    until_history_complete(&chat).await;

    assert_eq!(found(&chat, "newer").await, ["newer page"]);
    assert_eq!(found(&chat, "older").await, ["older page"]);
    assert_eq!(found(&chat, "latest").await, ["latest message"]);
    chat.all_taken().await;
    assert_eq!(chat.bodies(&target), ["latest message"]);
    assert_eq!(in_order(&chat).await, ["$p1", "$p0", "$latest"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn paging_back_through_history_the_backfill_fetched_asks_the_server_nothing() {
    let chat = with_history(
        "index-history-paging",
        vec![
            vec![text("$p0", "newer page", 30)],
            vec![text("$p1", "older page", 20)],
        ],
    )
    .await;
    let target = chat.open().await;
    until_history_complete(&chat).await;
    let fetched = chat.requests_with("/messages").len();

    let at_start = must(chat.session.timelines.load_previous(&target, 20).await);

    assert!(at_start);
    assert_eq!(
        chat.bodies(&target),
        ["older page", "newer page", "latest message"]
    );
    assert_eq!(chat.requests_with("/messages").len(), fetched);
}

/// The timeline went back a short way while the backfill's page from the
/// same gap was under way: that page still fits, behind what the timeline
/// placed, and the timeline goes on from where it ends.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_of_the_backfill_fits_behind_what_the_timeline_placed_meanwhile() {
    let held = HeldAnswers::default();
    let chat = signed_in("index-history-overlap").await;
    let _backfill_waits = chat.session.timelines.foreground_work();
    let holding = held.clone();
    chat.answer(move |line, _| {
        if !line.contains("/messages") {
            return None;
        }
        if line.contains("from=t1") && line.contains("limit=100") {
            let events = vec![
                text("$p0", "newest of history", 30),
                text("$p1", "older", 20),
                text("$p2", "oldest", 10),
            ];
            return Some(page(events, None).held_by(&holding));
        }
        if line.contains("from=t1") {
            return Some(page(vec![text("$p0", "newest of history", 30)], Some("u2")));
        }
        Some(page(vec![text("$p9", "fetched again", 5)], None))
    });
    join_with_gap(&chat).await;
    let target = chat.open().await;
    must(chat.session.timelines.load_previous(&target, 1).await);
    assert_eq!(
        chat.bodies(&target),
        ["newest of history", "latest message"]
    );
    let source = chat.session.timelines.clone();
    let backfill = tokio::spawn(async move { source.history_page(room(), Some("t1"), 100).await });
    held.until_arrived().await;
    held.release();
    assert!(must(backfill.await).is_ok());
    let fetched = chat.requests_with("/messages").len();

    let at_start = must(chat.session.timelines.load_previous(&target, 20).await);

    assert!(at_start);
    assert_eq!(
        chat.bodies(&target),
        ["oldest", "older", "newest of history", "latest message"]
    );
    assert_eq!(chat.requests_with("/messages").len(), fetched);
}

/// A limited sync left a gap inside what an open timeline shows, and closing
/// it failed for now; the backfill's page from the same token fills it, and
/// the timeline shows what it put there without anyone asking again.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_the_backfill_fills_inside_an_open_timeline_shows_what_filled_it() {
    let chat = Chat::start("index-fills-open-gap", false).await;
    let (asking, mut asked) = tokio::sync::mpsc::unbounded_channel();
    chat.answer(move |line, _| {
        if !line.contains("/messages") || !line.contains("from=before-e&") {
            return None;
        }
        if line.contains("limit=7 ") {
            return Some(page(vec![text("$d", "d", 4)], None));
        }
        let _ = asking.send(());
        Some(Route::with_status("500 Internal Server Error", json!({})))
    });
    chat.say(vec![text("$c", "c", 3)]).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["c"]).await;
    chat.deliver(json!({
        "timeline": [text("$e", "e", 5)],
        "prev_batch": "before-e",
        "limited": true,
    }))
    .await;
    must(asked.recv().await.ok_or("nothing was asked"));
    chat.until_bodies(&target, &["c", "e"]).await;

    let filled = chat
        .session
        .timelines
        .history_page(room(), Some("before-e"), 7)
        .await;

    assert!(filled.is_ok(), "{filled:?}");
    assert_eq!(chat.bodies(&target), ["c", "d", "e"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn messages_arriving_during_the_backfill_are_found_once() {
    let held = HeldAnswers::default();
    let chat = signed_in("index-live-and-history").await;
    let holding = held.clone();
    chat.answer(move |line, _| {
        line.contains("/messages")
            .then(|| page(vec![text("$p0", "latest but old", 30)], None).held_by(&holding))
    });
    join_with_gap(&chat).await;
    held.until_arrived().await;

    chat.say(vec![text("$new", "latest and new", 1_001)]).await;
    assert_eq!(
        found(&chat, "latest").await,
        ["latest and new", "latest message"]
    );

    held.release();
    until_history_complete(&chat).await;
    assert_eq!(
        found(&chat, "latest").await,
        ["latest and new", "latest message", "latest but old"]
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_arriving_after_the_page_of_its_message_is_what_is_found() {
    let chat = with_history(
        "index-history-live-edit",
        vec![vec![text("$old", "first draft", 30)]],
    )
    .await;
    until_history_complete(&chat).await;

    chat.say(vec![edit_of("$old", "$edit", "final wording", 1_001)])
        .await;

    assert!(found(&chat, "draft").await.is_empty());
    assert_eq!(found(&chat, "wording").await, ["final wording"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_on_a_newer_page_than_its_message_is_what_is_found() {
    let chat = with_history(
        "index-history-edit-first",
        vec![
            vec![edit_of("$old", "$edit", "final wording", 40)],
            vec![text("$old", "first draft", 30)],
        ],
    )
    .await;
    until_history_complete(&chat).await;

    assert!(found(&chat, "draft").await.is_empty());
    assert_eq!(found(&chat, "wording").await, ["final wording"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_edit_on_the_page_of_its_message_is_what_is_found() {
    let chat = with_history(
        "index-history-edit-same",
        vec![vec![
            edit_of("$old", "$edit", "final wording", 40),
            text("$old", "first draft", 30),
        ]],
    )
    .await;
    until_history_complete(&chat).await;

    assert!(found(&chat, "draft").await.is_empty());
    assert_eq!(found(&chat, "wording").await, ["final wording"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_arriving_after_the_page_of_its_message_takes_it_out() {
    let chat = with_history(
        "index-history-live-redaction",
        vec![vec![text("$old", "regrettable words", 30)]],
    )
    .await;
    until_history_complete(&chat).await;
    assert_eq!(found(&chat, "regrettable").await, ["regrettable words"]);

    chat.say(vec![redaction_of("$old", "$r", 1_001)]).await;

    assert!(found(&chat, "regrettable").await.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_on_a_newer_page_than_its_message_keeps_it_out() {
    let chat = with_history(
        "index-history-redaction-first",
        vec![
            vec![redaction_of("$old", "$r", 40)],
            vec![text("$old", "regrettable words", 30)],
        ],
    )
    .await;
    until_history_complete(&chat).await;

    assert!(found(&chat, "regrettable").await.is_empty());
    let old = must(OwnedEventId::try_from("$old"));
    let state = IndexSource::messages(&chat.session.timelines, room(), vec![old]).await;
    assert!(matches!(must(state).as_slice(), [(_, MessageState::Gone)]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_the_server_hands_out_redacted_is_not_found() {
    let mut redacted = text("$old", "", 30);
    redacted["content"] = json!({});
    redacted["unsigned"] = json!({ "redacted_because": redaction_of("$old", "$r", 40) });
    let chat = with_history("index-history-redacted", vec![vec![redacted]]).await;
    until_history_complete(&chat).await;

    assert_eq!(found(&chat, "latest").await, ["latest message"]);
    let oldest = must(
        chat.session
            .search
            .coverage(room())
            .await
            .oldest_indexed
            .ok_or("none"),
    );
    assert_eq!(oldest, 1_000);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_ignored_is_not_found_in_history_either() {
    let chat = with_history(
        "index-history-ignored",
        vec![vec![
            by(CAROL, "$a", "the shared word", 31),
            text("$b", "the shared word again", 30),
        ]],
    )
    .await;
    ignore(&chat, &[CAROL]).await;
    until_history_complete(&chat).await;

    assert_eq!(found(&chat, "shared").await, ["the shared word again"]);

    ignore(&chat, &[]).await;
    assert_eq!(found(&chat, "shared").await.len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_of_history_is_found_once_its_key_arrives() {
    let chat = signed_in("index-history-late-key").await;
    let bob = Writer::new(&chat).await;
    chat.app.server.state().to_device_limit = Some(0);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({ "msgtype": "m.text", "body": "secret from long ago" });
    let (event, _) = bob.encrypted("$late", content, 15).await;
    answer_history(&chat, vec![vec![event]]);
    join_with_gap(&chat).await;
    until_history_complete(&chat).await;
    assert!(found(&chat, "secret").await.is_empty());

    chat.app.server.state().to_device_limit = None;

    until_found(&chat, "secret", &["secret from long ago"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_the_timeline_loads_is_found_without_the_backfill_fetching_it() {
    let chat = signed_in("index-paging").await;
    let _backfill_waits = chat.session.timelines.foreground_work();
    answer_history(&chat, vec![vec![text("$p0", "older page", 30)]]);
    join_with_gap(&chat).await;
    let target = chat.open().await;
    assert!(found(&chat, "older").await.is_empty());

    let loaded = chat.session.timelines.load_previous(&target, 20).await;

    assert!(loaded.is_ok(), "{loaded:?}");
    assert_eq!(found(&chat, "older").await, ["older page"]);
}

/// Bob in front on a server of his own, and Alice behind him on the chat's,
/// each with history to fetch.
#[tokio::test(crate = "crate::testing::scoped")]
async fn paging_in_front_holds_back_the_backfill_of_the_account_behind() {
    let app = App::start_under("index-two-accounts", SyncPolicy::AllOnline).await;
    let alice = app.login("alice").await;
    let Some(session) = alice.session() else {
        panic!("the account has no session");
    };
    let chat = Chat {
        app,
        account: alice,
        session,
    };
    let other = TestServer::start().await;
    other.state().sync_waits = true;
    let login = PasswordLogin {
        homeserver_url: other.url.clone(),
        username: "bob".to_owned(),
        password: "bob-pass".to_owned(),
        device_id: None,
        expected_user_id: None,
    };
    must(
        chat.app
            .manager
            .password_login(&chat.app.issued(), login)
            .await,
    );
    let bob = chat.app.foreground();
    let Some(bobs_session) = bob.session() else {
        panic!("the account has no session");
    };
    let held = HeldAnswers::default();
    let holding = held.clone();
    other.state().rooms_api = Some(Box::new(move |line, _| {
        line.contains("/messages")
            .then(|| page(vec![text("$b0", "bobs page", 30)], None).held_by(&holding))
    }));
    answer_history(&chat, vec![vec![text("$a0", "alices page", 30)]]);

    let target = TimelineTarget::room(room());
    let foreground = bobs_session.timelines.foreground_work();
    let members = vec![member(ALICE, "join", None), member(BOB, "join", None)];
    let mut joined = new_room(members, true);
    joined["timeline"] = json!([text("$latest", "latest message", 1_000)]);
    joined["prev_batch"] = json!("t1");
    joined["limited"] = json!(true);
    other
        .state()
        .room_responses
        .push_back(json!({ "rooms": { ROOM: joined } }));
    chat.app.heard.until_listed(ROOM).await;
    must(bobs_session.timelines.open(&target).await);
    join_with_gap(&chat).await;
    let paging = {
        let timelines = bobs_session.timelines.clone();
        let target = target.clone();
        tokio::spawn(async move { timelines.load_previous(&target, 20).await })
    };
    held.until_arrived().await;
    assert!(chat.requests_with("/messages").is_empty());

    held.release();
    assert!(must(paging.await).is_ok());
    assert!(chat.requests_with("/messages").is_empty());

    drop(foreground);
    until_found(&chat, "alices", &["alices page"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_of_history_without_its_key_asks_the_backup_for_it() {
    let chat = signed_in("index-history-backup").await;
    let created = chat.session.security.create_backup().await;
    assert!(created.is_ok(), "{created:?}");
    let bob = Writer::new(&chat).await;
    chat.app.server.state().to_device_limit = Some(0);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({ "msgtype": "m.text", "body": "secret from long ago" });
    let (event, _) = bob.encrypted("$late", content, 15).await;
    answer_history(&chat, vec![vec![event]]);

    join_with_gap(&chat).await;

    let asked = || {
        let requests = chat.requests_with("/room_keys/keys/");
        requests.iter().any(|(line, _)| line.starts_with("GET"))
    };
    while !asked() {
        tokio::task::yield_now().await;
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn history_the_backfill_could_not_read_is_found_once_a_backup_opens() {
    let chat = signed_in("index-late-backup").await;
    let bob = Writer::new(&chat).await;
    chat.app.server.state().to_device_limit = Some(0);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({ "msgtype": "m.text", "body": "secret from long ago" });
    let (event, session) = bob.encrypted("$late", content, 15).await;
    answer_history(&chat, vec![vec![event]]);
    join_with_gap(&chat).await;
    until_history_complete(&chat).await;
    assert!(found(&chat, "secret").await.is_empty());
    let key = backup_on_server(&chat, &bob, "1", Some(&session)).await;

    open_backup(&chat, &key).await;

    until_found(&chat, "secret", &["secret from long ago"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn keys_of_the_backfill_show_as_decrypting_only_once_a_page_wants_them() {
    let chat = signed_in("index-not-decrypting").await;
    let bob = Writer::new(&chat).await;
    chat.app.server.state().to_device_limit = Some(0);
    bob.device.send_room_key(ALICE, room()).await;
    let content = json!({ "msgtype": "m.text", "body": "secret from long ago" });
    let (event, session) = bob.encrypted("$late", content, 15).await;
    let key = backup_on_server(&chat, &bob, "1", Some(&session)).await;
    open_backup(&chat, &key).await;
    let held = chat.app.server.requests.hold(ROOM_KEY);
    answer_history(&chat, vec![vec![event.clone()]]);
    join_with_gap(&chat).await;
    held.until_arrived().await;
    let timelines = &chat.session.timelines;
    assert!(!timelines.is_decrypting(room()));

    let page = [must(Raw::from_json_string(event.to_string()))];
    timelines
        .decrypt_page(room(), &page, KeyRequest::History)
        .await;

    assert!(timelines.is_decrypting(room()));
    held.release();
    until_found(&chat, "secret", &["secret from long ago"]).await;
    chat.session.security.until_room_keys_settled(room()).await;
    assert!(!timelines.is_decrypting(room()));
    assert_eq!(chat.app.server.requests.count(ROOM_KEY), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_passing_server_failure_of_the_history_gets_over_by_itself() {
    let chat = signed_in("index-history-503").await;
    let failed = Arc::new(AtomicBool::new(false));
    chat.answer(move |line, _| {
        if !line.contains("/messages") {
            return None;
        }
        if !failed.swap(true, Ordering::SeqCst) {
            let unavailable = json!({ "errcode": "M_UNKNOWN", "error": "busy" });
            return Some(Route::with_status("503 Service Unavailable", unavailable));
        }
        Some(page(vec![text("$p0", "older page", 30)], None))
    });

    join_with_gap(&chat).await;

    until_history_complete(&chat).await;
    assert_eq!(found(&chat, "older").await, ["older page"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_connection_lost_on_the_history_comes_back_with_the_server() {
    let chat = signed_in("index-history-hang-up").await;
    let hung_up = Arc::new(AtomicBool::new(false));
    chat.answer(move |line, _| {
        if !line.contains("/messages") {
            return None;
        }
        if !hung_up.swap(true, Ordering::SeqCst) {
            return Some(Route::hang_up());
        }
        Some(page(vec![text("$p0", "older page", 30)], None))
    });
    join_with_gap(&chat).await;
    while chat.requests_with("/messages").is_empty() {
        tokio::task::yield_now().await;
    }

    chat.say(vec![text("$next", "next message", 2_000)]).await;

    until_history_complete(&chat).await;
    assert_eq!(found(&chat, "older").await, ["older page"]);
}

fn context_of(event: Value, before: Vec<Value>) -> Route {
    Route::ok(json!({
        "event": event,
        "events_before": before,
        "events_after": [],
        "start": "before",
        "end": "after",
        "state": [],
    }))
}

/// A room that had no encryption at first: nothing about these reads any
/// differently, but only a request ever brought them here.
#[tokio::test(crate = "crate::testing::scoped")]
async fn plain_history_of_a_focused_timeline_is_found() {
    let chat = Chat::start("index-focused-plain", true).await;
    let _backfill_waits = chat.session.timelines.foreground_work();
    chat.answer(|line, _| {
        line.contains("/context/").then(|| {
            context_of(
                text("$focus", "focused words", 20),
                vec![text("$before", "words from before", 10)],
            )
        })
    });

    must(
        chat.session
            .timelines
            .open_focused(&focused_on("$focus"))
            .await,
    );

    assert_eq!(found(&chat, "focused").await, ["focused words"]);
    assert_eq!(found(&chat, "before").await, ["words from before"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn plain_history_of_a_thread_page_is_found() {
    let chat = Chat::start("index-thread-plain", true).await;
    let _backfill_waits = chat.session.timelines.foreground_work();
    chat.say(vec![text("$root", "thread root", 5)]).await;
    let mut reply = text("$reply", "answer in the thread", 10);
    reply["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": "$root" });
    chat.answer(move |line, _| {
        line.contains("/relations/")
            .then(|| Route::ok(json!({ "chunk": [reply.clone()] })))
    });

    let target = thread_of("$root");
    must(chat.session.timelines.open(&target).await);
    must(chat.session.timelines.load_previous(&target, 20).await);

    assert_eq!(found(&chat, "answer").await, ["answer in the thread"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redacted_copy_of_an_edit_on_a_focused_page_takes_the_edit_away() {
    let chat = Chat::start("index-focused-redacted-edit", true).await;
    chat.say(vec![
        text("$a", "original wording", 1),
        edit_of("$a", "$edit", "regretted wording", 2),
    ])
    .await;
    assert_eq!(found(&chat, "regretted").await, ["regretted wording"]);
    let mut redacted = by(BOB, "$edit", "", 2);
    redacted["content"] = json!({});
    redacted["unsigned"] = json!({ "redacted_because": redaction_of("$edit", "$r", 3) });
    chat.answer(move |line, _| {
        line.contains("/context/")
            .then(|| context_of(text("$focus", "focused words", 5), vec![redacted.clone()]))
    });

    must(
        chat.session
            .timelines
            .open_focused(&focused_on("$focus"))
            .await,
    );

    let indexed = || chat.session.search.indexed_events(room(), "regretted");
    while !indexed().await.is_empty() {
        tokio::task::yield_now().await;
    }
    assert_eq!(found(&chat, "original").await, ["original wording"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_account_switch_takes_nothing_along_and_loses_nothing() {
    let chat = signed_in("index-switch").await;
    let held = HeldAnswers::default();
    let holding = held.clone();
    chat.answer(move |line, _| {
        if line.contains("/messages") && line.contains("from=t1") {
            return Some(page(vec![text("$p1", "newer page", 30)], Some("t2")));
        }
        (line.contains("/messages") && line.contains("from=t2"))
            .then(|| page(vec![text("$p2", "older page", 20)], None).held_by(&holding))
    });
    join_with_gap(&chat).await;
    held.until_arrived().await;
    let alice = chat.account.id().clone();

    let other = TestServer::start().await;
    other.state().sync_waits = true;
    let login = PasswordLogin {
        homeserver_url: other.url.clone(),
        username: "bob".to_owned(),
        password: "bob-pass".to_owned(),
        device_id: None,
        expected_user_id: None,
    };
    must(
        chat.app
            .manager
            .password_login(&chat.app.issued(), login)
            .await,
    );
    held.until_hung_up().await;
    assert!(!chat.account.is_running());
    let announced = chat.app.heard.named("search_index_coverage").len();
    held.release();

    must(
        chat.app
            .manager
            .switch_account(&chat.app.issued(), alice.as_str())
            .await,
    );
    let Some(session) = chat.app.foreground().session() else {
        panic!("the account came back without a session");
    };
    chat.app
        .heard
        .until(|heard| {
            let coverage = heard
                .iter()
                .filter(|heard| heard.name == "search_index_coverage");
            coverage
                .skip(announced)
                .any(|heard| heard.data["historyComplete"] == true)
        })
        .await;

    let back = Chat {
        session,
        account: chat.account.clone(),
        app: chat.app,
    };
    assert_eq!(found(&back, "newer").await, ["newer page"]);
    assert_eq!(found(&back, "older").await, ["older page"]);
    assert_eq!(back.requests_with("from=t1").len(), 1);
    assert_eq!(back.requests_with("from=t2").len(), 2);
}

/// A room that turns encrypted only once its whole history is here, paged
/// back to its start in the clear, has nothing left to fetch.
#[tokio::test(crate = "crate::testing::scoped")]
async fn history_paged_to_its_start_before_the_room_turned_encrypted_is_complete() {
    let chat = signed_in("index-late-encryption").await;
    answer_history(&chat, vec![vec![text("$p0", "older page", 30)]]);
    let members = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    let mut joined = new_room(members, false);
    joined["timeline"] = json!([text("$latest", "latest message", 1_000)]);
    joined["prev_batch"] = json!("t1");
    joined["limited"] = json!(true);
    chat.app.sync_rooms(json!({ ROOM: joined })).await;
    let target = chat.open().await;
    let at_start = must(chat.session.timelines.load_previous(&target, 20).await);
    assert!(at_start);

    let encryption = state_event(
        "m.room.encryption",
        "",
        json!({ "algorithm": "m.megolm.v1.aes-sha2" }),
    );
    chat.deliver(json!({ "required_state": [encryption], "timeline": [encryption] }))
        .await;

    until_history_complete(&chat).await;
    assert_eq!(found(&chat, "older").await, ["older page"]);
    assert!(chat.requests_with("limit=100").is_empty());
}
