//! Filling a gap while others go for it too, and sync moves what is around it.

use super::{Chat, ROOM, must, room, text};
use crate::rooms::event_log::stored_event;
use crate::runtime::MatrixRuntime;
use crate::runtime::testing::{App, SessionEnder};
use meteor_dto::SyncState;
use meteor_net::testing::{HeldAnswers, Route};
use meteor_store::{ChunkEventPosition, ChunkRow};
use ruma::{OwnedEventId, serde::Raw};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::mpsc;

/// Walks the chain from its newest chunk and returns its events, oldest
/// first, after checking that nothing is cut off from it and that both
/// directions tell the same chain.
async fn whole_chain(chat: &Chat) -> Vec<OwnedEventId> {
    let read = chat.session.store.read(|tx| {
        let all = tx.chunks(room())?;
        let mut events = Vec::new();
        let mut reached = BTreeSet::new();
        let mut newer = None;
        let mut chunk = tx.last_chunk(room())?;
        while let Some(row) = chunk {
            assert_eq!(row.next, newer, "chunk {} points elsewhere", row.chunk_id);
            assert!(reached.insert(row.chunk_id), "the chain runs in a circle");
            let mut held = tx.chunk_events(room(), row.chunk_id)?;
            held.reverse();
            events.extend(held);
            newer = Some(row.chunk_id);
            chunk = match row.prev {
                Some(prev) => tx.chunk(room(), prev)?,
                None => None,
            };
        }
        let stored: BTreeSet<_> = all.iter().map(|row| row.chunk_id).collect();
        assert_eq!(reached, stored, "chunks are cut off from the chain");
        events.reverse();
        Ok(events)
    });
    must(read.await)
}

fn ids(wanted: &[&str]) -> Vec<OwnedEventId> {
    let parsed = wanted.iter().map(|id| OwnedEventId::try_from(*id));
    parsed.map(must).collect()
}

async fn restarted(chat: Chat) -> Chat {
    let Chat {
        app,
        session,
        account,
    } = chat;
    drop((session, account));
    let (server, dir) = app.stop().await;
    let ender = SessionEnder::default();
    let runtime = Arc::new(MatrixRuntime::new(ender.callback()));
    let app = App::on(server, dir, runtime, ender).await;
    app.heard.until_listed(ROOM).await;
    let account = app.foreground();
    let Some(session) = account.session() else {
        panic!("the account has no session");
    };
    Chat {
        app,
        account,
        session,
    }
}

fn page(events: Vec<Value>) -> Route {
    Route::ok(json!({ "chunk": events, "start": "start" }))
}

/// A hole between `$c` and `$e`, whose `/messages` the background task has
/// asked for and the test still holds back.
async fn with_a_held_fill(name: &str) -> (Chat, HeldAnswers, mpsc::UnboundedReceiver<()>) {
    let chat = Chat::start(name, false).await;
    let held = HeldAnswers::default();
    let (asking, mut asked) = mpsc::unbounded_channel();
    let holding = held.clone();
    chat.answer(move |line, _| {
        (line.contains("/messages") && line.contains("from=before-e&")).then(|| {
            let _ = asking.send(());
            page(vec![text("$d", "d", 4)]).held_by(&holding)
        })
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
    (chat, held, asked)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_limited_batch_starting_on_a_known_event_skipped_nothing() {
    let chat = Chat::start("gap-overlap", false).await;
    chat.say(vec![
        text("$a", "a", 1),
        text("$b", "b", 2),
        text("$c", "c", 3),
    ])
    .await;
    chat.deliver(json!({
        "timeline": [text("$b", "b", 2), text("$c", "c", 3), text("$d", "d", 4)],
        "prev_batch": "before-b",
        "limited": true,
    }))
    .await;

    let target = chat.open().await;

    chat.until_bodies(&target, &["a", "b", "c", "d"]).await;
    assert!(chat.requests_with("from=before-b").is_empty());
    assert_eq!(whole_chain(&chat).await, ids(&["$a", "$b", "$c", "$d"]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn two_going_for_one_gap_take_turns_and_only_the_first_asks() {
    let (chat, held, mut asked) = with_a_held_fill("gap-turns").await;
    let target = chat.open().await;
    let timelines = chat.session.timelines.clone();
    let foreground_target = target.clone();
    let foreground = tokio::spawn(async move { timelines.close_gaps_of(&foreground_target).await });

    let in_line = async {
        while chat.session.timelines.inner.rooms.gap_turn_takers(room()) < 2 {
            tokio::task::yield_now().await;
        }
    };
    tokio::select! {
        () = in_line => {}
        _ = asked.recv() => panic!("the second filler did not wait for the first"),
    }
    held.release();

    must(must(foreground.await));
    chat.until_bodies(&target, &["c", "d", "e"]).await;
    assert_eq!(chat.requests_with("from=before-e&").len(), 1);
    assert_eq!(whole_chain(&chat).await, ids(&["$c", "$d", "$e"]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_for_a_gap_that_sync_replaced_is_dropped() {
    let chat = Chat::start("gap-replaced", false).await;
    let held = HeldAnswers::default();
    let (asking, mut asked) = mpsc::unbounded_channel();
    let holding = held.clone();
    chat.answer(move |line, _| {
        if !line.contains("/messages") {
            return None;
        }
        if line.contains("from=before-e&") {
            let _ = asking.send(());
            return Some(page(vec![text("$stale", "stale", 4)]).held_by(&holding));
        }
        line.contains("from=replaced&")
            .then(|| page(vec![text("$d", "d", 4)]))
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

    chat.deliver(json!({
        "timeline": [text("$e", "e", 5), text("$f", "f", 6)],
        "prev_batch": "replaced",
        "limited": true,
    }))
    .await;
    held.release();

    chat.until_bodies(&target, &["c", "d", "e", "f"]).await;
    assert_eq!(whole_chain(&chat).await, ids(&["$c", "$d", "$e", "$f"]));

    let chat = restarted(chat).await;
    assert_eq!(whole_chain(&chat).await, ids(&["$c", "$d", "$e", "$f"]));
    let target = chat.open().await;
    chat.until_bodies(&target, &["c", "d", "e", "f"]).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_page_that_lost_its_gap_to_a_newer_one_leaves_the_chain_alone() {
    let (chat, held, _asked) = with_a_held_fill("gap-outrun").await;
    let target = chat.open().await;
    chat.deliver(json!({
        "timeline": [text("$g", "g", 7)],
        "prev_batch": "before-g",
        "limited": true,
    }))
    .await;
    chat.answer(|line, _| {
        (line.contains("/messages") && line.contains("from=before-g&"))
            .then(|| page(vec![text("$f", "f", 6)]))
    });
    held.release();

    chat.until_bodies(&target, &["c", "d", "e", "f", "g"]).await;
    assert_eq!(
        whole_chain(&chat).await,
        ids(&["$c", "$d", "$e", "$f", "$g"])
    );
}

/// A piece of the chain the import of an SDK-based build's data leaves.
enum Imported {
    Events(Vec<Value>),
    Gap(&'static str),
}

/// Writes `chain`, oldest first, the way the import does: below chunk zero.
async fn imported(chat: &Chat, chain: Vec<Imported>) {
    let last = chain.len() as i64;
    let written = chat.session.store.write_replayable(move |tx| {
        for (index, piece) in chain.iter().enumerate() {
            let chunk_id = index as i64 - last;
            let (events, gap_token): (&[Value], _) = match piece {
                Imported::Events(events) => (events, None),
                Imported::Gap(token) => (&[], Some((*token).to_owned())),
            };
            tx.put_chunk(&ChunkRow {
                room_id: room().to_owned(),
                chunk_id,
                prev: (index > 0).then(|| chunk_id - 1),
                next: (chunk_id < -1).then(|| chunk_id + 1),
                gap_token,
            })?;
            for (position, event) in events.iter().enumerate() {
                let raw = must(Raw::from_json_string(event.to_string()));
                let Some(stored) = stored_event(room(), &raw) else {
                    panic!("not an event: {event}");
                };
                tx.put_event(&stored)?;
                let position = position as i64;
                let at = ChunkEventPosition { chunk_id, position };
                tx.put_chunk_event(room(), at, &stored.event_id)?;
            }
        }
        Ok(())
    });
    must(written.await);
}

fn limited_at(id: &str, body: &str, ts: u64, prev_batch: &str) -> Value {
    json!({ "timeline": [text(id, body, ts)], "prev_batch": prev_batch, "limited": true })
}

fn further(events: Vec<Value>, end: &str) -> Route {
    Route::ok(json!({ "chunk": events, "start": "start", "end": end }))
}

/// Has the runtime go through what it may have given up on, and waits for it.
async fn bridge(chat: &Chat) {
    chat.session.sync.note_history_gap();
    while rooms_left_to_bridge(chat).await > 0 {
        tokio::task::yield_now().await;
    }
}

async fn rooms_left_to_bridge(chat: &Chat) -> usize {
    let read = chat
        .session
        .store
        .read(|tx| tx.rooms_with_old_history_gap());
    must(read.await).len()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn imported_history_stays_in_view_when_the_server_cannot_connect_it() {
    let chat = Chat::start("old-history-offline", false).await;
    chat.answer(|line, _| {
        line.contains("/messages").then(|| {
            let refusal = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
            Route::with_status("403 Forbidden", refusal)
        })
    });
    let old = vec![text("$a", "a", 1), text("$b", "b", 2)];
    imported(&chat, vec![Imported::Events(old)]).await;
    chat.deliver(limited_at("$z", "z", 26, "before-z")).await;

    let target = chat.open().await;
    chat.until_bodies(&target, &["a", "b", "z"]).await;
    let paged = chat.session.timelines.load_previous(&target, 20).await;

    assert!(paged.is_ok(), "{paged:?}");
    chat.until_bodies(&target, &["a", "b", "z"]).await;
    assert_eq!(rooms_left_to_bridge(&chat).await, 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn sync_has_imported_history_connected_page_by_page_until_it_meets_a_known_event() {
    let chat = Chat::start("old-history-bridged", false).await;
    chat.answer(|line, _| {
        if !line.contains("/messages") {
            return None;
        }
        if line.contains("from=before-z&") {
            let newest_first = vec![text("$y", "y", 25), text("$x", "x", 24)];
            return Some(further(newest_first, "before-x"));
        }
        line.contains("from=before-x&").then(|| {
            let newest_first = vec![text("$w", "w", 23), text("$b", "b", 2), text("$a", "a", 1)];
            further(newest_first, "never-followed")
        })
    });
    let old = vec![text("$a", "a", 1), text("$b", "b", 2)];
    imported(&chat, vec![Imported::Events(old)]).await;
    let target = chat.open().await;

    chat.deliver(limited_at("$z", "z", 26, "before-z")).await;

    chat.until_bodies(&target, &["a", "b", "w", "x", "y", "z"])
        .await;
    assert_eq!(
        whole_chain(&chat).await,
        ids(&["$a", "$b", "$w", "$x", "$y", "$z"])
    );
    assert_eq!(rooms_left_to_bridge(&chat).await, 0);
    assert!(chat.requests_with("from=never-followed").is_empty());
}

fn answer_bridging_pages(chat: &Chat, mut noticing: impl FnMut() + Send + 'static) {
    chat.answer(move |line, _| {
        if !line.contains("/messages") {
            return None;
        }
        if line.contains("from=before-z&") {
            noticing();
            return Some(further(vec![text("$y", "y", 25)], "before-y"));
        }
        line.contains("from=before-y&").then(|| {
            noticing();
            further(
                vec![text("$x", "x", 24), text("$a", "a", 1)],
                "never-followed",
            )
        })
    });
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn bridging_goes_a_page_per_turn_and_after_what_the_user_waits_for() {
    let chat = Chat::start("old-history-turns", false).await;
    let turns = chat.account.backfill_turns();
    let in_turn = Arc::new(Mutex::new(Vec::new()));
    let (noted, watched) = (in_turn.clone(), turns.clone());
    answer_bridging_pages(&chat, move || {
        must(noted.lock()).push(watched.turn_is_taken());
    });
    imported(&chat, vec![Imported::Events(vec![text("$a", "a", 1)])]).await;
    let target = chat.open().await;

    let user_waits = turns.foreground_work();
    chat.deliver(limited_at("$z", "z", 26, "before-z")).await;
    turns.until_in_line(1).await;
    assert!(chat.requests_with("from=before-z&").is_empty());

    drop(user_waits);
    chat.until_bodies(&target, &["a", "x", "y", "z"]).await;
    assert_eq!(*must(in_turn.lock()), [true, true]);
    turns.until_in_line(0).await;
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn bridging_asks_for_nothing_until_sync_is_up_to_date() {
    let chat = Chat::start("old-history-sync-first", false).await;
    let turns = chat.account.backfill_turns();
    let sync = chat.session.sync.clone();
    let states = sync.subscribe_to_states();
    let asked_while = Arc::new(Mutex::new(Vec::new()));
    let noted = asked_while.clone();
    answer_bridging_pages(&chat, move || must(noted.lock()).push(*states.borrow()));
    imported(&chat, vec![Imported::Events(vec![text("$a", "a", 1)])]).await;
    let target = chat.open().await;

    let user_waits = turns.foreground_work();
    chat.deliver(limited_at("$z", "z", 26, "before-z")).await;
    turns.until_in_line(1).await;
    // Only a stopped sync stays behind: a running one says it is up to date
    // again with every round.
    sync.stop_syncing().await;
    // The stop shows only after `stop_syncing` returns.
    let mut behind = sync.subscribe_to_states();
    let _ = behind.wait_for(|state| *state != SyncState::Idle).await;
    drop(user_waits);
    turns.until_in_line(0).await;
    assert!(chat.requests_with("from=before-z&").is_empty());

    sync.start_syncing();
    chat.until_bodies(&target, &["a", "x", "y", "z"]).await;
    assert_eq!(*must(asked_while.lock()), [SyncState::Idle; 2]);
}

async fn until_history_complete(chat: &Chat, complete: bool) {
    while chat.session.search.coverage(room()).await.history_complete != complete {
        tokio::task::yield_now().await;
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_search_backfill_fetches_no_page_of_what_a_bridge_fetches() {
    let chat = Chat::start("old-history-backfill", true).await;
    answer_bridging_pages(&chat, || {});
    imported(&chat, vec![Imported::Events(vec![text("$a", "a", 1)])]).await;
    let target = chat.open().await;
    let search = chat.session.search.clone();
    let turns = chat.account.backfill_turns();
    until_history_complete(&chat, true).await;

    let user_waits = turns.foreground_work();
    chat.deliver(limited_at("$z", "z", 26, "before-z")).await;
    until_history_complete(&chat, false).await;
    drop(user_waits);

    chat.until_bodies(&target, &["a", "x", "y", "z"]).await;
    until_history_complete(&chat, true).await;

    assert_eq!(chat.requests_with("from=before-z&").len(), 1);
    assert_eq!(chat.requests_with("from=before-y&").len(), 1);
    assert_eq!(search.indexed_events(room(), "y").await, ["$y"]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_later_gap_of_a_room_with_imported_history_hides_none_of_it_and_gets_connected_too() {
    let chat = Chat::start("old-history-later-gap", false).await;
    let server_is_back = Arc::new(AtomicBool::new(false));
    let back = server_is_back.clone();
    chat.answer(move |line, _| {
        if !line.contains("/messages") {
            return None;
        }
        if !back.load(Ordering::SeqCst) {
            let refusal = json!({ "errcode": "M_FORBIDDEN", "error": "no" });
            return Some(Route::with_status("403 Forbidden", refusal));
        }
        if line.contains("from=before-z&") {
            return Some(page(vec![text("$y", "y", 25), text("$a", "a", 1)]));
        }
        line.contains("from=before-zz&")
            .then(|| page(vec![text("$z+", "z+", 27), text("$z", "z", 26)]))
    });
    imported(&chat, vec![Imported::Events(vec![text("$a", "a", 1)])]).await;
    chat.deliver(limited_at("$z", "z", 26, "before-z")).await;
    chat.deliver(limited_at("$zz", "zz", 28, "before-zz")).await;

    let target = chat.open().await;
    chat.until_bodies(&target, &["a", "z", "zz"]).await;

    server_is_back.store(true, Ordering::SeqCst);
    bridge(&chat).await;

    chat.until_bodies(&target, &["a", "y", "z", "z+", "zz"])
        .await;
    assert_eq!(rooms_left_to_bridge(&chat).await, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_of_a_room_without_imported_history_stays_for_the_user_to_go_back_through() {
    let chat = Chat::start("no-old-history", false).await;
    chat.say(vec![text("$a", "a", 1)]).await;
    chat.deliver(limited_at("$z", "z", 26, "before-z")).await;

    assert_eq!(rooms_left_to_bridge(&chat).await, 0);
    bridge(&chat).await;
    assert!(chat.requests_with("from=before-z").is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn bridging_ends_at_the_start_of_the_room_when_nothing_overlaps() {
    let chat = Chat::start("old-history-to-start", false).await;
    chat.answer(|line, _| {
        (line.contains("/messages") && line.contains("from=before-z&"))
            .then(|| page(vec![text("$y", "y", 25)]))
    });
    let old = vec![text("$a", "a", 1)];
    imported(&chat, vec![Imported::Events(old)]).await;
    chat.deliver(limited_at("$z", "z", 26, "before-z")).await;

    bridge(&chat).await;

    assert_eq!(whole_chain(&chat).await, ids(&["$a", "$y", "$z"]));
    assert_eq!(rooms_left_to_bridge(&chat).await, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_gap_inside_imported_history_filled_over_pages_is_never_taken_for_the_cold_start() {
    let chat = Chat::start("old-history-inner-gap", false).await;
    chat.answer(|line, _| {
        if !line.contains("/messages") {
            return None;
        }
        if line.contains("from=inside&") {
            return Some(further(vec![text("$d", "d", 4)], "further"));
        }
        if line.contains("from=further&") {
            return Some(further(vec![text("$c", "c", 3)], "furthest"));
        }
        line.contains("from=furthest&")
            .then(|| page(vec![text("$b", "b", 2), text("$a", "a", 1)]))
    });
    let chain = vec![
        Imported::Events(vec![text("$a", "a", 1)]),
        Imported::Gap("inside"),
        Imported::Events(vec![text("$e", "e", 5)]),
    ];
    imported(&chat, chain).await;
    let target = chat.open().await;
    chat.until_bodies(&target, &["e"]).await;

    for _ in 0..3 {
        let paged = chat.session.timelines.load_previous(&target, 1).await;
        assert!(paged.is_ok(), "{paged:?}");
        assert_eq!(rooms_left_to_bridge(&chat).await, 0);
    }

    assert_eq!(
        whole_chain(&chat).await,
        ids(&["$a", "$b", "$c", "$d", "$e"])
    );
}
