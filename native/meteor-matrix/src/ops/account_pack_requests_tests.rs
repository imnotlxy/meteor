use super::*;
use ruma::{EventId, owned_room_id};
use serde_json::json;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::sync::oneshot;

fn all_of(room_id: &str) -> Wanted {
    BTreeMap::from([(room_id_of(room_id), WantedPacks::All)])
}

fn room_id_of(room_id: &str) -> OwnedRoomId {
    RoomId::parse(room_id).unwrap_or_else(|error| panic!("{error:?}"))
}

fn fetched(room_id: &str, packs: &[(&str, &str)]) -> Fetched {
    BTreeMap::from([(
        room_id_of(room_id),
        packs
            .iter()
            .map(|(state_key, shortcode)| {
                (
                    (*state_key).to_owned(),
                    PackState {
                        event_id: EventId::parse(format!("${shortcode}")).ok(),
                        content: json!({"images": {*shortcode: {}}}),
                    },
                )
            })
            .collect(),
    )])
}

fn contents(answer: &Answer, room_id: &str) -> Vec<String> {
    answer
        .contents
        .get(&room_id_of(room_id))
        .map(|packs| packs.keys().cloned().collect())
        .unwrap_or_default()
}

fn failure() -> NetError {
    NetError::NotSignedIn
}

async fn answered(
    connection: &Arc<PackConnection>,
    wanted: Wanted,
    result: Result<Fetched, NetError>,
) -> Answer {
    connection
        .packs(&AccountTasks::new(), wanted, move |_| async move {
            result.map(Sent::from)
        })
        .await
}

/// A request whose answer the test gives once it was sent.
struct Pending {
    sent: oneshot::Receiver<()>,
    answer: oneshot::Sender<Result<Fetched, NetError>>,
    task: tokio::task::JoinHandle<Answer>,
}

fn pending(connection: &Arc<PackConnection>, wanted: Wanted, sends: &Arc<AtomicUsize>) -> Pending {
    let (sent_tx, sent) = oneshot::channel();
    let (answer, answer_rx) = oneshot::channel();
    let connection = connection.clone();
    let sends = sends.clone();
    let task = tokio::spawn(async move {
        connection
            .packs(&AccountTasks::new(), wanted, move |_| async move {
                sends.fetch_add(1, Ordering::SeqCst);
                let _ = sent_tx.send(());
                answer_rx
                    .await
                    .unwrap_or_else(|_| Err(failure()))
                    .map(Sent::from)
            })
            .await
    });
    Pending { sent, answer, task }
}

async fn joined(task: tokio::task::JoinHandle<Answer>) -> Answer {
    task.await.unwrap_or_else(|error| panic!("{error:?}"))
}

/// Lets the spawned requests run as far as they can.
async fn settle() {
    for _ in 0..16 {
        tokio::task::yield_now().await;
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_failed_request_answers_with_the_packs_last_fetched() {
    let connection = Arc::new(PackConnection::default());
    let room = "!room:localhost";

    let first = answered(
        &connection,
        all_of(room),
        Ok(fetched(room, &[("cats", "cat")])),
    )
    .await;
    let offline = answered(&connection, all_of(room), Err(failure())).await;

    assert_eq!(contents(&first, room), ["cats"]);
    assert_eq!(offline, first);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_empty_answer_clears_the_packs() {
    let connection = Arc::new(PackConnection::default());
    let room = "!room:localhost";

    answered(
        &connection,
        all_of(room),
        Ok(fetched(room, &[("cats", "cat")])),
    )
    .await;
    let cleared = answered(&connection, all_of(room), Ok(Fetched::new())).await;
    let offline = answered(&connection, all_of(room), Err(failure())).await;

    assert_eq!(
        cleared.contents.get(&room_id_of(room)),
        Some(&BTreeMap::new())
    );
    assert!(cleared.unknown.is_empty());
    assert_eq!(offline, cleared);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_never_answered_for_is_unknown_when_the_request_fails() {
    let connection = Arc::new(PackConnection::default());
    let room = "!room:localhost";
    let other = "!other:localhost";
    answered(
        &connection,
        all_of(room),
        Ok(fetched(room, &[("cats", "cat")])),
    )
    .await;
    let mut both = all_of(room);
    both.insert(
        room_id_of(other),
        WantedPacks::Keys(BTreeSet::from(["dogs".to_owned()])),
    );

    let offline = answered(&connection, both, Err(failure())).await;

    assert_eq!(contents(&offline, room), ["cats"]);
    assert_eq!(offline.unknown, [room_id_of(other)]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_known_key_answers_for_it_alone_and_not_for_all_packs() {
    let connection = Arc::new(PackConnection::default());
    let room = "!room:localhost";
    let dogs = BTreeMap::from([(
        room_id_of(room),
        WantedPacks::Keys(BTreeSet::from(["dogs".to_owned()])),
    )]);
    answered(
        &connection,
        dogs.clone(),
        Ok(fetched(room, &[("dogs", "dog")])),
    )
    .await;

    let only_dogs = answered(&connection, dogs, Err(failure())).await;
    let all = answered(&connection, all_of(room), Err(failure())).await;

    assert_eq!(contents(&only_dogs, room), ["dogs"]);
    assert_eq!(all.unknown, [room_id_of(room)]);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_same_packs_asked_for_meanwhile_share_one_request() {
    let connection = Arc::new(PackConnection::default());
    let sends = Arc::new(AtomicUsize::new(0));
    let room = "!room:localhost";
    let mut first = pending(&connection, all_of(room), &sends);
    let _ = (&mut first.sent).await;
    let second = pending(&connection, all_of(room), &sends);
    settle().await;

    let _ = first.answer.send(Ok(fetched(room, &[("cats", "cat")])));

    let (first, second) = (joined(first.task).await, joined(second.task).await);
    assert_eq!(contents(&first, room), ["cats"]);
    assert_eq!(second, first);
    assert_eq!(sends.load(Ordering::SeqCst), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn changes_during_a_request_add_a_single_follow_up() {
    let connection = Arc::new(PackConnection::default());
    let sends = Arc::new(AtomicUsize::new(0));
    let room = "!room:localhost";
    let mut stale = pending(&connection, all_of(room), &sends);
    let _ = (&mut stale.sent).await;

    connection.note_change();
    let mut follow_up = pending(&connection, all_of(room), &sends);
    settle().await;
    connection.note_change();
    let joining = pending(&connection, all_of(room), &sends);
    settle().await;
    assert_eq!(sends.load(Ordering::SeqCst), 1, "the follow-up waits");

    let _ = stale.answer.send(Ok(fetched(room, &[("cats", "cat")])));
    let _ = (&mut follow_up.sent).await;
    let _ = follow_up
        .answer
        .send(Ok(fetched(room, &[("cats", "cat"), ("dogs", "dog")])));

    assert_eq!(contents(&joined(stale.task).await, room), ["cats"]);
    let follow_up = joined(follow_up.task).await;
    assert_eq!(contents(&follow_up, room), ["cats", "dogs"]);
    assert_eq!(joined(joining.task).await, follow_up);
    assert_eq!(sends.load(Ordering::SeqCst), 2);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_queued_request_for_packs_no_longer_asked_for_is_not_sent() {
    let connection = Arc::new(PackConnection::default());
    let sends = Arc::new(AtomicUsize::new(0));
    let (old, new) = ("!old:localhost", "!new:localhost");
    answered(
        &connection,
        all_of(old),
        Ok(fetched(old, &[("cats", "cat")])),
    )
    .await;
    let mut running = pending(&connection, all_of(new), &sends);
    let _ = (&mut running.sent).await;
    let left_behind = pending(&connection, all_of(old), &sends);
    settle().await;
    let current = pending(&connection, all_of(new), &sends);
    settle().await;

    let _ = running.answer.send(Ok(fetched(new, &[("dogs", "dog")])));

    assert_eq!(contents(&joined(left_behind.task).await, old), ["cats"]);
    assert_eq!(contents(&joined(current.task).await, new), ["dogs"]);
    assert_eq!(sends.load(Ordering::SeqCst), 1);
}

/// The tasks of an ended account are gone with the request they ran, and
/// whoever waits for it gets what is known instead of waiting on.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_ended_accounts_request_leaves_nobody_waiting() {
    let connection = Arc::new(PackConnection::default());
    let tasks = AccountTasks::new();
    let room = "!room:localhost";
    let (sent_tx, sent) = oneshot::channel();
    let waiter = {
        let (connection, tasks) = (connection.clone(), tasks.clone());
        tokio::spawn(async move {
            connection
                .packs(&tasks, all_of(room), move |_| async move {
                    let _ = sent_tx.send(());
                    std::future::pending().await
                })
                .await
        })
    };
    let _ = sent.await;

    tasks.end().await;

    assert_eq!(joined(waiter).await, Answer::default());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_rooms_answered_for_are_known() {
    let connection = Arc::new(PackConnection::default());
    let room = owned_room_id!("!room:localhost");
    answered(
        &connection,
        all_of(room.as_str()),
        Ok(fetched(room.as_str(), &[("cats", "cat")])),
    )
    .await;

    assert!(connection.has_answered_for(&room));
    assert!(!connection.has_answered_for(&owned_room_id!("!other:localhost")));
}

/// Whatever the server said before, or says to a request sent before sync
/// took the change in, the store knows better.
#[tokio::test(crate = "crate::testing::scoped")]
async fn an_answer_older_than_a_sync_change_is_not_taken_in() {
    let connection = Arc::new(PackConnection::default());
    let room = owned_room_id!("!room:localhost");
    let wanted = all_of(room.as_str());
    let sends = Arc::new(AtomicUsize::new(0));
    answered(
        &connection,
        wanted.clone(),
        Ok(fetched(room.as_str(), &[("cats", "cat")])),
    )
    .await;

    let mut request = pending(&connection, wanted.clone(), &sends);
    (&mut request.sent)
        .await
        .unwrap_or_else(|_| panic!("not sent"));
    connection.note_rooms_changed(std::iter::once(&room));
    let _ = request
        .answer
        .send(Ok(fetched(room.as_str(), &[("cats", "cat")])));
    let answer = joined(request.task).await;

    assert_eq!(answer.unknown, std::slice::from_ref(&room));
    assert!(answer.contents.is_empty());
    let fresh = answered(
        &connection,
        wanted,
        Ok(fetched(room.as_str(), &[("dogs", "dog")])),
    )
    .await;
    assert_eq!(contents(&fresh, room.as_str()), ["dogs"]);
}

/// Sync commits a change before it reports it, and a request can end in between.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_overtaken_before_sync_reports_it_is_not_answered_from_memory() {
    let connection = Arc::new(PackConnection::default());
    let room = owned_room_id!("!room:localhost");
    let earlier = fetched(room.as_str(), &[("cats", "cat")]);
    answered(&connection, all_of(room.as_str()), Ok(earlier)).await;
    let sent = Sent {
        fetched: Fetched::new(),
        overtaken: BTreeSet::from([room.clone()]),
    };

    let answer = connection
        .packs(
            &AccountTasks::new(),
            all_of(room.as_str()),
            move |_| async move { Ok(sent) },
        )
        .await;

    assert!(contents(&answer, room.as_str()).is_empty());
    assert_eq!(answer.unknown, std::slice::from_ref(&room));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_overtaken_on_the_way_is_left_as_it_was_and_named() {
    let connection = Arc::new(PackConnection::default());
    let room = owned_room_id!("!room:localhost");
    let sent = Sent {
        fetched: fetched(room.as_str(), &[("cats", "cat")]),
        overtaken: BTreeSet::from([room.clone()]),
    };

    let answer = connection
        .packs(
            &AccountTasks::new(),
            all_of(room.as_str()),
            move |_| async move { Ok(sent) },
        )
        .await;

    assert!(!connection.has_answered_for(&room));
    assert_eq!(answer.unknown, std::slice::from_ref(&room));
    assert_eq!(answer.overtaken, BTreeSet::from([room]));
}
