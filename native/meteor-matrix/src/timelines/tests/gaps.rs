//! Filling a gap while others go for it too, and sync moves what is around it.

use super::{Chat, ROOM, must, room, text};
use crate::runtime::MatrixRuntime;
use crate::runtime::testing::{App, SessionEnder};
use meteor_net::testing::{HeldAnswers, Route};
use ruma::OwnedEventId;
use serde_json::{Value, json};
use std::{collections::BTreeSet, sync::Arc};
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
