//! Searching every room at once: the clear ones on the homeserver or in the
//! store, the encrypted one in the index, and their results in one order.

use super::{Chat, ROOM, event, must, text};
use crate::crypto::test_server::{ALICE, BOB};
use crate::runtime::testing::{member, new_room, state_event};
use crate::search::GlobalMessageSearchRequest;
use meteor_dto::{GlobalMessageSearchPage, MessageSearchFilterData};
use meteor_net::testing::{HeldAnswers, Route};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

const CLEAR: &str = "!clear:localhost";
const OTHER: &str = "!other:localhost";
const CAROL: &str = "@carol:localhost";

fn clear_room() -> Value {
    let mut state = vec![
        member(ALICE, "join", None),
        member(BOB, "join", Some("Bob")),
    ];
    state.push(state_event(
        "m.room.create",
        "",
        json!({ "room_version": "11" }),
    ));
    new_room(state, false)
}

/// Alice in an encrypted room and two clear ones.
async fn in_three_rooms(name: &str) -> Chat {
    let chat = Chat::start(name, true).await;
    chat.app
        .sync_rooms(json!({ CLEAR: clear_room(), OTHER: clear_room() }))
        .await;
    chat
}

fn said_in(room: &str, id: &str, body: &str, ts: u64) -> Value {
    let mut said = text(id, body, ts);
    said["room_id"] = json!(room);
    said
}

async fn say_in(chat: &Chat, room: &str, events: Vec<Value>) {
    chat.app
        .sync_rooms(json!({ room: { "timeline": events } }))
        .await;
}

fn results(found: Vec<Value>, next_batch: Option<&str>) -> Route {
    let results: Vec<Value> = found
        .into_iter()
        .map(|result| json!({ "rank": 1.0, "result": result }))
        .collect();
    Route::ok(json!({
        "search_categories": { "room_events": {
            "count": results.len(),
            "next_batch": next_batch,
            "results": results,
        }},
    }))
}

fn request(limit: u32, cursor: Option<String>) -> GlobalMessageSearchRequest {
    GlobalMessageSearchRequest {
        query: "needle".to_owned(),
        filter: MessageSearchFilterData::default(),
        limit,
        use_server_search: true,
        cursor,
    }
}

async fn search(chat: &Chat, request: GlobalMessageSearchRequest) -> GlobalMessageSearchPage {
    must(chat.session.search_all_messages(request).await)
}

fn ids(page: &GlobalMessageSearchPage) -> Vec<(&str, &str)> {
    page.results
        .iter()
        .map(|result| (result.room_id.as_str(), result.message.id.as_str()))
        .collect()
}

fn rooms_asked_for(body: &Value) -> &Value {
    &body["search_categories"]["room_events"]["filter"]["rooms"]
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn one_request_without_rooms_searches_the_clear_rooms() {
    let chat = in_three_rooms("global-one-request").await;
    chat.answer(|line, _| {
        line.contains("/search").then(|| {
            let found = vec![
                said_in(OTHER, "$o", "needle there", 20),
                said_in(CLEAR, "$c", "needle here", 10),
            ];
            results(found, None)
        })
    });

    let page = search(&chat, request(10, None)).await;

    assert_eq!(ids(&page), [(OTHER, "$o"), (CLEAR, "$c")]);
    assert_eq!(page.cursor, None);
    assert!(!page.searched_stored_messages);
    assert!(!page.skipped_encrypted_rooms);
    assert_eq!(page.results[0].message.sender_name, "Bob");
    let asked = chat.requests_with("/search");
    assert_eq!(asked.len(), 1);
    assert!(rooms_asked_for(&asked[0].1).is_null());
    let criteria = &asked[0].1["search_categories"]["room_events"];
    assert_eq!(criteria["search_term"], "needle");
    assert_eq!(criteria["filter"]["limit"], 10);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_the_server_finds_elsewhere_is_left_out() {
    let chat = in_three_rooms("global-elsewhere").await;
    chat.answer(|line, _| {
        line.contains("/search").then(|| {
            let found = vec![
                said_in("!left:localhost", "$l", "needle of a room left", 30),
                said_in(ROOM, "$e", "needle the server cannot have read", 20),
                said_in(CLEAR, "$c", "needle here", 10),
            ];
            results(found, None)
        })
    });

    let page = search(&chat, request(10, None)).await;

    assert_eq!(ids(&page), [(CLEAR, "$c")]);
}

/// continuwuity gives the rooms one after the other, each newest first, so
/// that a page is not in order as a whole.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_the_server_did_not_order_comes_out_newest_first() {
    let chat = in_three_rooms("global-unordered").await;
    chat.answer(|line, _| {
        line.contains("/search").then(|| {
            let found = vec![
                said_in(CLEAR, "$c2", "needle here again", 30),
                said_in(CLEAR, "$c1", "needle here", 10),
                said_in(OTHER, "$o", "needle there", 20),
            ];
            results(found, None)
        })
    });

    let page = search(&chat, request(10, None)).await;

    assert_eq!(ids(&page), [(CLEAR, "$c2"), (OTHER, "$o"), (CLEAR, "$c1")]);
}

/// The server's pages and the index's hits interleave, and a page ends in
/// the middle of both.
#[tokio::test(crate = "crate::testing::scoped")]
async fn the_newest_of_the_server_and_the_index_come_first() {
    let chat = in_three_rooms("global-merge").await;
    chat.say(vec![
        text("$e1", "needle one", 10),
        text("$e3", "needle three", 30),
        text("$e5", "needle five", 50),
    ])
    .await;
    chat.answer(|line, _| {
        if !line.contains("/search") {
            return None;
        }
        if line.contains("next_batch=second") {
            return Some(results(vec![said_in(OTHER, "$s2", "needle", 20)], None));
        }
        let found = vec![
            said_in(CLEAR, "$s6", "needle", 60),
            said_in(OTHER, "$s4", "needle", 40),
        ];
        Some(results(found, Some("second")))
    });

    let first = search(&chat, request(4, None)).await;

    assert_eq!(
        ids(&first),
        [(CLEAR, "$s6"), (ROOM, "$e5"), (OTHER, "$s4"), (ROOM, "$e3")]
    );
    assert!(first.cursor.is_some());

    let second = search(&chat, request(4, first.cursor)).await;

    assert!(!second.restarted);
    assert_eq!(ids(&second), [(OTHER, "$s2"), (ROOM, "$e1")]);
    assert_eq!(second.cursor, None);
    assert_eq!(chat.requests_with("/search").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_as_long_as_what_is_left_is_followed_by_an_empty_one() {
    let chat = in_three_rooms("global-boundary").await;
    chat.say(vec![
        text("$e1", "needle one", 10),
        text("$e2", "needle two", 20),
    ])
    .await;
    chat.answer(|line, _| line.contains("/search").then(|| results(Vec::new(), None)));

    let first = search(&chat, request(2, None)).await;
    assert_eq!(ids(&first), [(ROOM, "$e2"), (ROOM, "$e1")]);

    let last = search(&chat, request(2, first.cursor)).await;
    assert!(last.results.is_empty());
    assert_eq!(last.cursor, None);
}

/// More results than asked for tell of a server that gives a page of each
/// room: following its cursor would skip that many results in every room.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_paging_each_room_is_asked_room_by_room_from_then_on() {
    let chat = in_three_rooms("global-per-room").await;
    let clear = |id: &str, ts| said_in(CLEAR, id, "needle", ts);
    let other = |id: &str, ts| said_in(OTHER, id, "needle", ts);
    chat.answer(move |line, body| {
        if !line.contains("/search") {
            return None;
        }
        let continues = line.contains("next_batch=2");
        let rooms = rooms_asked_for(body);
        Some(if rooms.is_null() {
            let found = vec![
                clear("$c4", 40),
                clear("$c3", 30),
                other("$o2", 35),
                other("$o1", 5),
            ];
            results(found, Some("4"))
        } else if rooms[0] == CLEAR && continues {
            results(vec![clear("$c2", 20), clear("$c1", 10)], None)
        } else if rooms[0] == CLEAR {
            results(vec![clear("$c4", 40), clear("$c3", 30)], Some("2"))
        } else {
            results(vec![other("$o2", 35), other("$o1", 5)], None)
        })
    });

    let mut cursor = None;
    let mut found = Vec::new();
    loop {
        let page = search(&chat, request(2, cursor)).await;
        assert!(page.results.len() <= 2);
        found.extend(page.results.iter().map(|result| result.message.id.clone()));
        cursor = page.cursor;
        if cursor.is_none() {
            break;
        }
    }

    assert_eq!(found, ["$c4", "$o2", "$c3", "$c2", "$c1", "$o1"]);
    let asked = chat.requests_with("/search");
    assert!(asked.iter().all(|(line, _)| !line.contains("next_batch=4")));
    let of_all_rooms = asked
        .iter()
        .filter(|(_, body)| rooms_asked_for(body).is_null());
    assert_eq!(of_all_rooms.count(), 1);
}

async fn ignore(chat: &Chat, user: &str) {
    let list = json!({
        "type": "m.ignored_user_list",
        "content": { "ignored_users": { user: {} } },
    });
    chat.app
        .sync_response(json!({}), json!({ "account_data": { "global": [list] } }))
        .await;
}

async fn all_pages(chat: &Chat, limit: u32) -> Vec<String> {
    let mut cursor = None;
    let mut found = Vec::new();
    loop {
        let page = search(chat, request(limit, cursor)).await;
        found.extend(page.results.iter().map(|result| result.message.id.clone()));
        cursor = page.cursor;
        if cursor.is_none() {
            return found;
        }
    }
}

/// The first page of a room may hold nothing to show and the room more
/// pages all the same.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_whose_first_page_is_all_of_someone_ignored_is_asked_on() {
    let chat = in_three_rooms("global-per-room-ignored").await;
    ignore(&chat, CAROL).await;
    let ignored = |id: &str, ts| {
        let mut said = event(
            id,
            CAROL,
            ts,
            json!({ "msgtype": "m.text", "body": "needle" }),
        );
        said["room_id"] = json!(CLEAR);
        said
    };
    let other = |id: &str, ts| said_in(OTHER, id, "needle", ts);
    chat.answer(move |line, body| {
        if !line.contains("/search") {
            return None;
        }
        let continues = line.contains("next_batch=2");
        let rooms = rooms_asked_for(body);
        let of_clear = vec![ignored("$x2", 40), ignored("$x1", 30)];
        let of_other = vec![other("$o2", 35), other("$o1", 5)];
        Some(if rooms.is_null() {
            results([of_clear, of_other].concat(), Some("4"))
        } else if rooms[0] == CLEAR && continues {
            results(vec![said_in(CLEAR, "$c1", "needle", 10)], None)
        } else if rooms[0] == CLEAR {
            results(of_clear, Some("2"))
        } else {
            results(of_other, None)
        })
    });

    let found = all_pages(&chat, 2).await;

    assert_eq!(found, ["$o2", "$c1", "$o1"]);
}

/// The server knows that the account is out of a room before a sync tells
/// this device.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_the_server_refuses_does_not_fail_the_other_rooms() {
    let chat = in_three_rooms("global-per-room-forbidden").await;
    chat.answer(move |line, body| {
        if !line.contains("/search") {
            return None;
        }
        let rooms = rooms_asked_for(body);
        let of_other = vec![
            said_in(OTHER, "$o2", "needle", 35),
            said_in(OTHER, "$o1", "needle", 5),
        ];
        Some(if rooms.is_null() {
            let of_clear = vec![
                said_in(CLEAR, "$c4", "needle", 40),
                said_in(CLEAR, "$c3", "needle", 30),
            ];
            results([of_clear, of_other].concat(), Some("4"))
        } else if rooms[0] == CLEAR {
            let mut route = Route::ok(json!({ "errcode": "M_FORBIDDEN", "error": "left" }));
            route.status = "403 Forbidden";
            route
        } else {
            results(of_other, None)
        })
    });

    let found = all_pages(&chat, 2).await;

    assert_eq!(found, ["$c4", "$o2", "$c3", "$o1"]);
}

/// Has the server find the same in both clear rooms for every request.
fn finding_in_both_rooms(chat: &Chat) {
    chat.answer(|line, _| {
        if line.contains("/leave") {
            return Some(Route::ok(json!({})));
        }
        line.contains("/search").then(|| {
            let found = vec![
                said_in(CLEAR, "$c2", "needle", 40),
                said_in(OTHER, "$o2", "needle", 30),
                said_in(CLEAR, "$c1", "needle", 20),
                said_in(OTHER, "$o1", "needle", 10),
            ];
            results(found, Some("more"))
        })
    });
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn leaving_a_room_starts_the_search_over_without_it() {
    let chat = in_three_rooms("global-left").await;
    finding_in_both_rooms(&chat);
    let first = search(&chat, request(2, None)).await;
    assert_eq!(ids(&first), [(CLEAR, "$c2"), (OTHER, "$o2")]);
    assert!(!first.restarted);

    must(crate::ops::leave_room(&chat.account, CLEAR).await);
    let again = search(&chat, request(2, first.cursor)).await;

    assert!(again.restarted);
    assert_eq!(ids(&again), [(OTHER, "$o2"), (OTHER, "$o1")]);
    let asked = chat.requests_with("/search");
    assert_eq!(asked.len(), 2);
    assert!(!asked[1].0.contains("next_batch"));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_turning_encrypted_starts_the_search_over_without_the_servers_results_of_it() {
    let chat = in_three_rooms("global-turned-encrypted").await;
    finding_in_both_rooms(&chat);
    let first = search(&chat, request(2, None)).await;
    assert_eq!(ids(&first), [(CLEAR, "$c2"), (OTHER, "$o2")]);

    let encryption = state_event(
        "m.room.encryption",
        "",
        json!({ "algorithm": "m.megolm.v1.aes-sha2" }),
    );
    chat.app
        .sync_rooms(json!({ CLEAR: { "required_state": [encryption] } }))
        .await;
    let again = search(&chat, request(2, first.cursor)).await;

    assert!(again.restarted);
    assert_eq!(ids(&again), [(OTHER, "$o2"), (OTHER, "$o1")]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn leaving_an_encrypted_room_starts_the_search_over_without_it() {
    let chat = in_three_rooms("global-left-encrypted").await;
    chat.say(vec![text("$e2", "needle", 50), text("$e1", "needle", 5)])
        .await;
    finding_in_both_rooms(&chat);
    let first = search(&chat, request(2, None)).await;
    assert_eq!(ids(&first), [(ROOM, "$e2"), (CLEAR, "$c2")]);

    must(crate::ops::leave_room(&chat.account, ROOM).await);
    let again = search(&chat, request(2, first.cursor)).await;

    assert!(again.restarted);
    assert_eq!(ids(&again), [(CLEAR, "$c2"), (OTHER, "$o2")]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_cursor_leading_back_ends_the_search() {
    let chat = in_three_rooms("global-cursor-loop").await;
    chat.answer(|line, _| {
        line.contains("/search")
            .then(|| results(vec![said_in(CLEAR, "$c", "needle", 10)], Some("again")))
    });

    let first = search(&chat, request(1, None)).await;
    assert_eq!(ids(&first), [(CLEAR, "$c")]);
    let second = search(&chat, request(1, first.cursor)).await;

    assert!(second.results.is_empty());
    assert_eq!(second.cursor, None);
    assert_eq!(chat.requests_with("/search").len(), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn without_the_server_the_clear_rooms_are_searched_in_the_store() {
    let chat = in_three_rooms("global-stored").await;
    chat.say(vec![text("$e", "needle in the encrypted room", 20)])
        .await;
    say_in(
        &chat,
        CLEAR,
        vec![
            said_in(CLEAR, "$c1", "needle in a clear room", 10),
            said_in(CLEAR, "$c2", "nothing of the kind", 15),
        ],
    )
    .await;
    say_in(&chat, OTHER, vec![said_in(OTHER, "$o", "a needle too", 30)]).await;

    let page = search(
        &chat,
        GlobalMessageSearchRequest {
            use_server_search: false,
            ..request(10, None)
        },
    )
    .await;

    assert_eq!(ids(&page), [(OTHER, "$o"), (ROOM, "$e"), (CLEAR, "$c1")]);
    assert_eq!(page.cursor, None);
    assert!(page.searched_stored_messages);
    assert_eq!(page.results[2].message.sender_name, "Bob");
    assert!(chat.requests_with("/search").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_stored_message_is_found_as_its_edit_reads() {
    let chat = in_three_rooms("global-stored-edit").await;
    let mut edit = said_in(CLEAR, "$edit", "* needle now", 20);
    edit["content"]["m.new_content"] = json!({ "msgtype": "m.text", "body": "needle now" });
    edit["content"]["m.relates_to"] = json!({ "rel_type": "m.replace", "event_id": "$c" });
    let said = said_in(CLEAR, "$c", "nothing yet", 10);
    say_in(&chat, CLEAR, vec![said, edit]).await;

    let page = search(
        &chat,
        GlobalMessageSearchRequest {
            use_server_search: false,
            ..request(10, None)
        },
    )
    .await;

    assert_eq!(ids(&page), [(CLEAR, "$c")]);
    assert_eq!(page.results[0].message.body, "needle now");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_date_range_applies_to_the_server_and_the_index() {
    let chat = in_three_rooms("global-dates").await;
    chat.say(vec![
        text("$e1", "needle too old", 10),
        text("$e2", "needle in range", 150),
        text("$e3", "needle too new", 250),
    ])
    .await;
    chat.answer(|line, _| {
        line.contains("/search").then(|| {
            let found = vec![
                said_in(CLEAR, "$s3", "needle", 260),
                said_in(CLEAR, "$s2", "needle", 160),
                said_in(CLEAR, "$s1", "needle", 20),
            ];
            results(found, Some("more"))
        })
    });
    let filter = MessageSearchFilterData {
        from_millis: Some(100),
        until_millis: Some(200),
        ..MessageSearchFilterData::default()
    };

    let page = search(
        &chat,
        GlobalMessageSearchRequest {
            filter,
            ..request(10, None)
        },
    )
    .await;

    assert_eq!(ids(&page), [(CLEAR, "$s2"), (ROOM, "$e2")]);
    assert_eq!(page.cursor, None);
    assert_eq!(chat.requests_with("/search").len(), 1);
}

fn by_carol(mut said: Value) -> Value {
    said["sender"] = json!(CAROL);
    said
}

fn of_carol() -> MessageSearchFilterData {
    MessageSearchFilterData {
        sender_ids: vec![CAROL.to_owned()],
        ..MessageSearchFilterData::default()
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_senders_asked_for_are_all_the_server_and_the_index_give() {
    let chat = in_three_rooms("global-senders").await;
    chat.say(vec![
        text("$e1", "needle of Bob", 10),
        by_carol(text("$e2", "needle of Carol", 20)),
    ])
    .await;
    chat.answer(|line, _| {
        line.contains("/search").then(|| {
            let found = vec![
                by_carol(said_in(CLEAR, "$s2", "needle", 40)),
                said_in(CLEAR, "$s1", "needle a server filtering badly sent", 30),
            ];
            results(found, None)
        })
    });

    let page = search(
        &chat,
        GlobalMessageSearchRequest {
            filter: of_carol(),
            ..request(10, None)
        },
    )
    .await;

    assert_eq!(ids(&page), [(CLEAR, "$s2"), (ROOM, "$e2")]);
    let asked = chat.requests_with("/search");
    let filter = &asked[0].1["search_categories"]["room_events"]["filter"];
    assert_eq!(filter["senders"], json!([CAROL]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_senders_asked_for_are_all_the_store_gives() {
    let chat = in_three_rooms("global-senders-stored").await;
    say_in(
        &chat,
        CLEAR,
        vec![
            said_in(CLEAR, "$c1", "needle of Bob", 10),
            by_carol(said_in(CLEAR, "$c2", "needle of Carol", 20)),
        ],
    )
    .await;

    let page = search(
        &chat,
        GlobalMessageSearchRequest {
            filter: of_carol(),
            use_server_search: false,
            ..request(10, None)
        },
    )
    .await;

    assert_eq!(ids(&page), [(CLEAR, "$c2")]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_term_the_index_cannot_look_for_leaves_the_encrypted_rooms_out() {
    let chat = in_three_rooms("global-symbols").await;
    chat.say(vec![text("$e", "what ?!", 10)]).await;
    chat.answer(|line, _| line.contains("/search").then(|| results(Vec::new(), None)));

    let page = search(
        &chat,
        GlobalMessageSearchRequest {
            query: "?!".to_owned(),
            ..request(10, None)
        },
    )
    .await;

    assert!(page.results.is_empty());
    assert!(page.skipped_encrypted_rooms);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_that_failed_is_there_when_asked_for_again() {
    let chat = in_three_rooms("global-retry").await;
    chat.say(vec![text("$e", "needle", 30)]).await;
    let continued = Arc::new(AtomicUsize::new(0));
    let counting = continued.clone();
    chat.answer(move |line, _| {
        if !line.contains("/search") {
            return None;
        }
        if !line.contains("next_batch=second") {
            let found = vec![said_in(CLEAR, "$s4", "needle", 40)];
            return Some(results(found, Some("second")));
        }
        if counting.fetch_add(1, Ordering::SeqCst) == 0 {
            let mut route = Route::ok(json!({ "errcode": "M_UNKNOWN", "error": "busy" }));
            route.status = "500 Internal Server Error";
            return Some(route);
        }
        Some(results(vec![said_in(CLEAR, "$s2", "needle", 20)], None))
    });

    let first = search(&chat, request(1, None)).await;
    assert_eq!(ids(&first), [(CLEAR, "$s4")]);
    let failed = chat
        .session
        .search_all_messages(request(1, first.cursor.clone()))
        .await;
    assert!(failed.is_err());

    let second = search(&chat, request(1, first.cursor.clone())).await;
    let third = search(&chat, request(1, first.cursor)).await;

    assert_eq!(ids(&second), [(ROOM, "$e")]);
    assert_eq!(ids(&third), [(CLEAR, "$s2")]);
    assert_eq!(third.cursor, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn cancelling_hangs_up_on_the_server() {
    let held = HeldAnswers::default();
    let chat = in_three_rooms("global-cancel").await;
    let holding = held.clone();
    chat.answer(move |line, _| {
        line.contains("/search")
            .then(|| results(vec![said_in(CLEAR, "$c", "needle", 10)], None).held_by(&holding))
    });
    let session = chat.session.clone();
    let searching =
        tokio::spawn(async move { session.search_all_messages(request(10, None)).await });
    held.until_arrived().await;

    chat.session.search.cancel_global();

    held.until_hung_up().await;
    let page = must(must(searching.await));
    assert!(page.results.is_empty());
    assert_eq!(page.cursor, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_search_takes_the_place_of_the_one_before() {
    let held = HeldAnswers::default();
    let chat = in_three_rooms("global-superseded").await;
    let holding = held.clone();
    chat.answer(move |line, body| {
        if !line.contains("/search") {
            return None;
        }
        let found = results(vec![said_in(CLEAR, "$c", "needle", 10)], Some("more"));
        let term = &body["search_categories"]["room_events"]["search_term"];
        Some(if term == "needle" {
            found.held_by(&holding)
        } else {
            found
        })
    });
    let session = chat.session.clone();
    let searching =
        tokio::spawn(async move { session.search_all_messages(request(1, None)).await });
    held.until_arrived().await;

    let newer = search(
        &chat,
        GlobalMessageSearchRequest {
            query: "other".to_owned(),
            ..request(1, None)
        },
    )
    .await;

    held.until_hung_up().await;
    assert!(must(must(searching.await)).results.is_empty());
    assert_eq!(ids(&newer), [(CLEAR, "$c")]);
    let stale = search(&chat, request(1, Some("0".to_owned()))).await;
    assert!(stale.results.is_empty());
    assert_eq!(stale.cursor, None);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_search_without_a_term_finds_nothing() {
    let chat = in_three_rooms("global-no-term").await;

    let page = search(
        &chat,
        GlobalMessageSearchRequest {
            query: "  ".to_owned(),
            ..request(10, None)
        },
    )
    .await;

    assert!(page.results.is_empty());
    assert_eq!(page.cursor, None);
    assert!(chat.requests_with("/search").is_empty());
}
