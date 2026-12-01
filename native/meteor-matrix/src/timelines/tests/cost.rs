//! What a server repeats costs nothing that grows with the room, and what
//! really changes still shows everywhere.

use super::{Chat, TimelineTarget, event, must, room, text, thread_of};
use crate::crypto::test_server::BOB;
use crate::runtime::testing::member;
use crate::timelines::RoomChange;
use meteor_store::query_stats::QueryStats;
use ruma::OwnedEventId;
use serde_json::{Value, json};

const MESSAGES: usize = 30;

fn messages() -> Vec<Value> {
    (0..MESSAGES)
        .map(|index| text(&format!("$m{index}"), "said", index as u64 + 1))
        .collect()
}

/// Bob said all of [`messages`], and the view shows that.
async fn shown(name: &str) -> (Chat, super::TimelineTarget) {
    let chat = Chat::start(name, false).await;
    chat.say(messages()).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == MESSAGES)
        .await;
    chat.session.timelines.take_largest_refresh(room());
    (chat, target)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sender_repeated_with_a_message_projects_only_that_message() {
    let (chat, target) = shown("cost-member").await;

    chat.deliver(json!({
        "required_state": [member(BOB, "join", Some("Bob"))],
        "timeline": [text("$new", "new", 100)],
    }))
    .await;
    chat.until_shown(&target, |shown| shown.len() == MESSAGES + 1)
        .await;

    assert!(chat.session.timelines.take_largest_refresh(room()) < MESSAGES);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_name_shows_on_all_that_its_owner_said() {
    let (chat, target) = shown("cost-rename").await;

    chat.deliver(json!({ "required_state": [member(BOB, "join", Some("Robert"))] }))
        .await;

    chat.until_shown(&target, |shown| {
        shown
            .iter()
            .all(|message| message["senderName"] == "Robert")
    })
    .await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn account_data_repeated_with_a_message_projects_only_that_message() {
    let (chat, target) = shown("cost-account-data").await;
    let list = json!({
        "type": "m.ignored_user_list",
        "content": { "ignored_users": { "@carol:localhost": {} } },
    });
    let repeated = json!({ "account_data": { "global": [list] } });
    chat.app.sync_response(json!({}), repeated.clone()).await;
    chat.say(vec![text("$first", "first", 100)]).await;
    chat.until_shown(&target, |shown| shown.len() == MESSAGES + 1)
        .await;
    chat.session.timelines.take_largest_refresh(room());

    chat.app.sync_response(json!({}), repeated).await;
    chat.say(vec![text("$second", "second", 101)]).await;
    chat.until_shown(&target, |shown| shown.len() == MESSAGES + 2)
        .await;

    assert!(chat.session.timelines.take_largest_refresh(room()) < MESSAGES);
}

const CAROL: &str = "@carol:localhost";
const FEW: usize = 10;
const MANY: usize = 100;
/// With a reaction each, fewer than a timeline opens with.
const REACTED: usize = 60;
const READERS: usize = 40;

fn said(count: usize) -> Vec<Value> {
    (0..count)
        .map(|index| text(&format!("$m{index}"), "said", index as u64 + 1))
        .collect()
}

fn reaction(target: &str, ts: u64) -> Value {
    let relates_to = json!({ "rel_type": "m.annotation", "event_id": target, "key": "👍" });
    let mut reaction = event(
        &format!("$on{}", &target[1..]),
        BOB,
        ts,
        json!({ "m.relates_to": relates_to }),
    );
    reaction["type"] = json!("m.reaction");
    reaction
}

/// Bob said `count` messages in a room of two, and the view shows them.
async fn loaded(name: &str, count: usize) -> (Chat, TimelineTarget) {
    let chat = Chat::start(name, false).await;
    chat.deliver(json!({ "joined_count": 2, "timeline": said(count) }))
        .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == count)
        .await;
    chat.all_taken().await;
    chat.session.timelines.take_largest_refresh(room());
    chat.session.timelines.take_change_costs(room());
    (chat, target)
}

/// What taking in `change` cost, and how many items it projected at most.
async fn cost_of_delivering(chat: &Chat, change: Value) -> (QueryStats, usize) {
    chat.deliver(change).await;
    chat.all_taken().await;
    let costs = chat.session.timelines.take_change_costs(room());
    let [cost] = costs[..] else {
        panic!("one change was to be taken in: {costs:?}");
    };
    (cost, chat.session.timelines.take_largest_refresh(room()))
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn someone_joining_costs_the_same_however_much_history_is_loaded() {
    let joining = || {
        json!({
            "joined_count": 4,
            "required_state": [member(CAROL, "join", Some("Carol"))],
        })
    };
    let (few, _) = loaded("cost-join-few", FEW).await;
    let (many, _) = loaded("cost-join-many", MANY).await;
    for chat in [&few, &many] {
        let third = json!({
            "joined_count": 3,
            "required_state": [member("@dave:localhost", "join", None)],
        });
        cost_of_delivering(chat, third).await;
    }

    let (in_few, _) = cost_of_delivering(&few, joining()).await;
    let (in_many, projected) = cost_of_delivering(&many, joining()).await;

    assert_eq!(in_few, in_many);
    assert_eq!(projected, 0);
}

/// The default rules tell a room of two from any other, so the step between
/// the two may change what is highlighted.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_member_count_the_push_rules_tell_apart_projects_everything_again() {
    const DAVE: &str = "@dave:localhost";
    let now = |count: u64, user: &str, membership: &str| {
        json!({
            "joined_count": count,
            "required_state": [member(user, membership, None)],
        })
    };
    let (chat, _) = loaded("cost-join-threshold", FEW).await;
    let (many, _) = loaded("cost-join-threshold-many", MANY).await;
    let (in_many, projected_in_many) = cost_of_delivering(&many, now(3, CAROL, "join")).await;
    assert!(projected_in_many >= MANY, "{projected_in_many}");
    let (in_few, projected) = cost_of_delivering(&chat, now(3, CAROL, "join")).await;
    assert!(projected >= FEW, "{projected}");
    // Projecting everything reads no more of the store for more history.
    assert_eq!(in_few.statements, in_many.statements);

    let (_, projected) = cost_of_delivering(&chat, now(4, DAVE, "join")).await;
    assert_eq!(projected, 0);

    let (_, projected) = cost_of_delivering(&chat, now(3, DAVE, "leave")).await;
    assert_eq!(projected, 0);

    let (_, projected) = cost_of_delivering(&chat, now(2, CAROL, "leave")).await;
    assert!(projected >= FEW, "{projected}");
}

async fn cost_of_opening_with_reactions(name: &str, count: usize) -> QueryStats {
    let chat = Chat::start(name, false).await;
    let mut events = said(count);
    for index in 0..count {
        events.push(reaction(&format!("$m{index}"), (count + index) as u64 + 1));
    }
    chat.say(events).await;
    let cost = chat
        .session
        .timelines
        .cost_of(room(), |core, tx, sink| {
            core.open_live(tx, TimelineTarget::room(room()), sink)
        })
        .await;
    let shown = chat.shown(&TimelineTarget::room(room()));
    assert_eq!(shown.len(), count);
    assert!(
        shown
            .iter()
            .all(|message| message["reactions"][0]["count"] == 1)
    );
    cost
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn opening_takes_as_many_statements_however_many_messages_have_reactions() {
    let few = cost_of_opening_with_reactions("cost-open-few", FEW).await;
    let many = cost_of_opening_with_reactions("cost-open-many", REACTED).await;
    assert_eq!(few.statements, many.statements);
}

async fn cost_of_rewriting(name: &str, count: usize) -> QueryStats {
    let (chat, _) = loaded(name, MANY).await;
    let ids: Vec<OwnedEventId> = (0..count)
        .map(|index| must(OwnedEventId::try_from(format!("$m{index}"))))
        .collect();
    chat.session
        .timelines
        .cost_of(room(), |core, tx, sink| core.take_rewritten(tx, ids, sink))
        .await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn events_read_anew_take_as_many_statements_however_many_they_are() {
    let few = cost_of_rewriting("cost-rewrite-few", FEW).await;
    let many = cost_of_rewriting("cost-rewrite-many", MANY).await;
    assert_eq!(few.statements, many.statements);
}

async fn cost_of_looking_for_missing_keys(name: &str, count: usize) -> QueryStats {
    let (chat, _) = loaded(name, count).await;
    chat.session
        .timelines
        .cost_of(room(), |core, tx, _| core.lacking_in_views(tx, true))
        .await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn looking_for_missing_keys_takes_as_many_statements_however_much_shows() {
    let few = cost_of_looking_for_missing_keys("cost-lacking-few", FEW).await;
    let many = cost_of_looking_for_missing_keys("cost-lacking-many", MANY).await;
    assert_eq!(few.statements, many.statements);
}

/// Nothing of a history in the clear is read to find that it lacks no key.
#[tokio::test(crate = "crate::testing::scoped")]
async fn looking_for_missing_keys_reads_no_event_that_has_its_key() {
    let cost = cost_of_looking_for_missing_keys("cost-lacking-none", MANY).await;
    assert_eq!(cost.rows, 0);
}

/// The replies of a thread are no part of its root, however many they are:
/// a page that holds the root reads none of them.
async fn cost_of_opening_on_a_thread_root(name: &str, replies: usize) -> QueryStats {
    let chat = Chat::start(name, false).await;
    let mut events: Vec<Value> = (0..replies)
        .map(|index| {
            let reply = text(&format!("$reply{index}"), "reply", index as u64 + 2);
            in_thread(reply, "$root")
        })
        .collect();
    events.push(text("$root", "root", 1));
    chat.say(events).await;
    // What was said since fills the page a timeline opens with, so that only
    // the root could bring the replies in.
    let later = crate::timelines::room::INITIAL_EVENTS - 1;
    chat.say(
        (0..later)
            .map(|index| text(&format!("$later{index}"), "later", 1000))
            .collect(),
    )
    .await;
    let cost = chat
        .session
        .timelines
        .cost_of(room(), |core, tx, sink| {
            core.open_live(tx, TimelineTarget::room(room()), sink)
        })
        .await;
    let shown = chat.shown(&TimelineTarget::room(room()));
    assert_eq!(shown.len(), later + 1);
    assert_eq!(shown[0]["threadSummary"]["numReplies"], replies);
    cost
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn opening_reads_as_many_rows_however_long_the_threads_of_its_page_are() {
    let short = cost_of_opening_on_a_thread_root("cost-thread-short", 1).await;
    let long = cost_of_opening_on_a_thread_root("cost-thread-long", 60).await;
    assert_eq!(short, long);
}

fn in_thread(mut event: Value, root: &str) -> Value {
    event["content"]["m.relates_to"] = json!({ "rel_type": "m.thread", "event_id": root });
    event
}

/// The room's receipts as they are read when one of them changed, with only
/// the room open and with a thread of it open as well.
async fn cost_of_receipts(name: &str, with_thread: bool) -> QueryStats {
    let chat = Chat::start(name, false).await;
    let mut events = said(FEW);
    events.push(in_thread(text("$reply", "reply", 50), "$m0"));
    let readers: serde_json::Map<String, Value> = (0..READERS)
        .map(|reader| {
            let read = json!({ "ts": 1, "thread_id": "main" });
            (format!("@reader{reader}:localhost"), read)
        })
        .collect();
    chat.say_with(events, json!({ "$m5": { "m.read": readers } }), vec![])
        .await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == FEW).await;
    if with_thread {
        let thread = thread_of("$m0");
        must(chat.session.timelines.open(&thread).await);
        chat.until_bodies(&thread, &["said", "reply"]).await;
    }
    chat.all_taken().await;
    let change = RoomChange {
        receipts: true,
        ..RoomChange::default()
    };
    chat.session
        .timelines
        .cost_of(room(), move |core, tx, sink| {
            core.take_change(tx, &change, false, sink)
        })
        .await
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_receipt_reads_the_rooms_receipts_once_for_all_its_views() {
    let alone = cost_of_receipts("cost-receipts-room", false).await;
    let with_thread = cost_of_receipts("cost-receipts-thread", true).await;
    assert!(
        with_thread.rows < alone.rows + READERS as u64,
        "{alone:?} {with_thread:?}"
    );
}

/// Only what has replies or a count is asked about as a thread.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_root_among_many_messages_still_shows_its_summary() {
    let chat = Chat::start("cost-summary", false).await;
    let mut events = said(FEW);
    events.push(in_thread(text("$reply", "reply", 50), "$m3"));
    chat.say(events).await;
    let target = chat.open().await;
    chat.until_shown(&target, |shown| shown.len() == FEW).await;
    let summaries = |shown: &[Value]| -> Vec<u64> {
        let summaries = shown.iter().map(|message| &message["threadSummary"]);
        summaries
            .map(|summary| summary["numReplies"].as_u64().unwrap_or(0))
            .collect()
    };
    let mut expected = vec![0; FEW];
    expected[3] = 1;
    assert_eq!(summaries(&chat.shown(&target)), expected);

    chat.say(vec![in_thread(text("$first", "first", 60), "$m7")])
        .await;
    expected[7] = 1;
    chat.until_shown(&target, |shown| summaries(shown) == expected)
        .await;
}

fn redaction(id: &str, target: &str, ts: u64) -> Value {
    let mut redaction = event(id, BOB, ts, json!({ "redacts": target }));
    redaction["type"] = json!("m.room.redaction");
    redaction["redacts"] = json!(target);
    redaction
}

/// What relates to an event is read for all the events of a page at once,
/// and what relates to that in turn.
#[tokio::test(crate = "crate::testing::scoped")]
async fn what_relates_to_a_relation_is_read_along_with_a_page() {
    let chat = Chat::start("cost-relations", false).await;
    let edit = json!({
        "msgtype": "m.text",
        "body": "* edited",
        "m.new_content": { "msgtype": "m.text", "body": "edited" },
        "m.relates_to": { "rel_type": "m.replace", "event_id": "$m0" },
    });
    chat.say(vec![
        event("$edit", BOB, 20, edit),
        reaction("$m0", 21),
        redaction("$unreact", "$onm0", 22),
        reaction("$m1", 23),
    ])
    .await;
    // Enough said since that the page a timeline opens with holds none of
    // those: only the messages they relate to bring them in.
    let mut page = said(2);
    let later = crate::timelines::room::INITIAL_EVENTS - page.len();
    page.extend((0..later).map(|index| text(&format!("$later{index}"), "later", 100)));
    chat.say(page).await;

    let target = chat.open().await;

    chat.until_shown(&target, |shown| shown.len() == later + 2)
        .await;
    let shown = chat.shown(&target);
    assert_eq!(shown[0]["body"], "edited");
    assert_eq!(shown[0]["reactions"], json!([]));
    assert_eq!(shown[1]["reactions"][0]["count"], 1);
}
