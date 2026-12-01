//! The queue's rows on their own, with nothing working them off: the tests
//! are the runner, so each step happens exactly when they say.

use super::{
    SendOutcome, SendQueue, SendUpdate,
    pipeline::NoUploader,
    queue::NewRow,
    request::{Lane, QueuedRequest, SendFailure, Target},
};
use crate::{
    rooms::{RoomRules, RoomsModel, new_room},
    testing::{ScratchDir, scratch_dir},
};
use meteor_store::{SendKind, SendRow, SendStage, Staleness, Store};
use ruma::{
    OwnedEventId, OwnedTransactionId, RoomId, owned_event_id, owned_room_id, owned_user_id, room_id,
};
use serde_json::{Value, json};
use std::sync::{Arc, mpsc};

fn room() -> &'static RoomId {
    room_id!("!room:localhost")
}

fn must<T, E: std::fmt::Debug>(result: Result<T, E>) -> T {
    match result {
        Ok(value) => value,
        Err(error) => panic!("{error:?}"),
    }
}

struct Fixture {
    queue: SendQueue,
    store: Arc<Store>,
    dir: ScratchDir,
}

impl Fixture {
    async fn new(name: &str) -> Self {
        let dir = scratch_dir(name);
        let store = Arc::new(must(Store::open(dir.join("meteor.sqlite3")).await));
        let user = owned_user_id!("@alice:localhost");
        let rules = Arc::new(RoomRules::new(true, |_| None));
        let rooms = must(RoomsModel::open(store.clone(), user.clone(), rules).await);
        let queue = SendQueue::new(
            store.clone(),
            Arc::new(rooms),
            user,
            Arc::new(NoUploader),
            Arc::default(),
        );
        Self { queue, store, dir }
    }

    fn change_schema(&self, sql: &str) {
        let connection = must(rusqlite::Connection::open(self.dir.join("meteor.sqlite3")));
        must(connection.execute_batch(sql));
    }

    fn refuse_redactions(&self) {
        let kind = SendKind::Redaction as i64;
        self.change_schema(&format!(
            "CREATE TRIGGER refuse_redactions BEFORE INSERT ON send_queue WHEN NEW.kind = {kind}
             BEGIN SELECT RAISE(ABORT, 'refused'); END"
        ));
    }

    fn accept_redactions(&self) {
        self.change_schema("DROP TRIGGER refuse_redactions");
    }

    async fn message(&self, body: &str) -> OwnedTransactionId {
        let request = QueuedRequest::new("m.room.message", json!({ "body": body }));
        self.enqueue(SendKind::Message, request).await
    }

    async fn on(&self, kind: SendKind, target: Target) -> OwnedTransactionId {
        let content = json!({ "m.relates_to": { "rel_type": "m.annotation", "key": "x" } });
        let request = QueuedRequest::new("m.reaction", content).acting_on(target);
        self.enqueue(kind, request).await
    }

    async fn enqueue(&self, kind: SendKind, request: QueuedRequest) -> OwnedTransactionId {
        must(self.queue.enqueue(room(), NewRow::new(kind, request)).await)
    }

    /// Runs `change`, whose row goes out and gets no answer between `change`
    /// writing it and finishing: the writer has one job at a time, and a job
    /// held behind that write keeps `change` from its next one.
    async fn gets_no_answer_during(&self, change: impl Future) {
        let mut updates = self.queue.subscribe();
        let (let_go, held) = mpsc::channel::<()>();
        let writer_held = self.store.write_durable(move |_| {
            let _ = held.recv();
            Ok(())
        });
        let row_goes = async {
            while !matches!(updates.recv().await, Ok(SendUpdate::Echo(_))) {}
            let row = self.claimed(Lane::Messages).await;
            self.queue.wait_for_server(&row).await;
            drop(let_go);
        };
        let (_, writer_held, ()) = tokio::join!(biased; change, writer_held, row_goes);
        must(writer_held);
    }

    async fn removal(&self) -> OwnedTransactionId {
        let target = Target::Event(owned_event_id!("$reaction"));
        let request = QueuedRequest::new("m.room.redaction", json!({})).acting_on(target);
        self.enqueue(SendKind::Redaction, request).await
    }

    async fn put_reaction_back(&self, removal: &OwnedTransactionId) {
        let target = Target::Event(owned_event_id!("$sent"));
        let request = QueuedRequest::new("m.reaction", json!({})).acting_on(target);
        let reaction = NewRow::new(SendKind::Reaction, request);
        let taken_back = self.queue.take_back_removal(room(), removal, reaction);
        must(taken_back.await);
    }

    async fn claim(&self, lane: Lane) -> Option<SendRow> {
        let mut wanted = None;
        for row in must(self.queue.claim_ready().await) {
            if wanted.is_none() && Lane::of(row.kind) == lane {
                wanted = Some(row);
            } else {
                self.queue.release(&row.txn_id).await;
            }
        }
        wanted
    }

    async fn row(&self, txn_id: &OwnedTransactionId) -> Option<SendRow> {
        let read = txn_id.clone();
        must(self.store.read(move |tx| tx.queued_send(&read)).await)
    }

    async fn request(&self, txn_id: &OwnedTransactionId) -> QueuedRequest {
        let Some(row) = self.row(txn_id).await else {
            panic!("{txn_id} is gone");
        };
        must(QueuedRequest::of(&row))
    }

    async fn sent(&self, row: SendRow, event_id: OwnedEventId) {
        must(self.queue.mark_sent(row, event_id).await);
    }

    async fn claimed(&self, lane: Lane) -> SendRow {
        match self.claim(lane).await {
            Some(row) => row,
            None => panic!("{lane:?} has nothing to send"),
        }
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_acts_on_a_queued_message_waits_and_then_gets_its_event() {
    let fixture = Fixture::new("queue-dependent").await;
    let parent = fixture.message("hi").await;
    let target = Target::Pending(parent.clone());
    let reaction = fixture.on(SendKind::Reaction, target).await;
    must(
        fixture
            .store
            .write_durable({
                let (parent, reaction) = (parent.clone(), reaction.clone());
                move |tx| {
                    let kind = meteor_store::SendDependencyKind::Event;
                    assert_eq!(tx.send_dependents(&parent)?, [(reaction, kind)]);
                    Ok(())
                }
            })
            .await,
    );

    assert!(fixture.claim(Lane::Aggregations).await.is_none());
    let row = fixture.claimed(Lane::Messages).await;
    fixture.sent(row, owned_event_id!("$parent")).await;

    let row = fixture.claimed(Lane::Aggregations).await;
    assert_eq!(row.txn_id, reaction);
    let request = must(QueuedRequest::of(&row));
    let event = owned_event_id!("$parent");
    assert_eq!(request.target_event(), Some(&event));
    assert_eq!(request.content["m.relates_to"]["event_id"], "$parent");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_redaction_of_a_queued_message_keeps_its_content_free_of_relations() {
    let fixture = Fixture::new("queue-dependent-redaction").await;
    let parent = fixture.message("hi").await;
    let redaction = QueuedRequest::new("m.room.redaction", json!({}))
        .acting_on(Target::Pending(parent.clone()));
    let redaction = fixture.enqueue(SendKind::Redaction, redaction).await;

    let row = fixture.claimed(Lane::Messages).await;
    fixture.sent(row, owned_event_id!("$parent")).await;

    let request = fixture.request(&redaction).await;
    assert_eq!(request.content, json!({}));
    assert_eq!(
        request.target,
        Some(Target::Event(owned_event_id!("$parent")))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn discarding_a_message_takes_along_what_acts_on_it() {
    let fixture = Fixture::new("queue-discard-children").await;
    let parent = fixture.message("hi").await;
    let target = Target::Pending(parent.clone());
    let reaction = fixture.on(SendKind::Reaction, target).await;

    assert!(must(fixture.queue.discard(&parent).await));

    assert!(fixture.row(&parent).await.is_none());
    assert!(fixture.row(&reaction).await.is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_on_its_way_when_discarded_is_redacted_once_it_arrives() {
    let fixture = Fixture::new("queue-discard-in-flight").await;
    let parent = fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    let mut updates = fixture.queue.subscribe();

    assert!(must(fixture.queue.discard(&parent).await));

    let gone = must(updates.recv().await);
    assert!(matches!(gone, SendUpdate::Gone { transaction_id, .. } if transaction_id == parent));
    assert!(fixture.claim(Lane::Aggregations).await.is_none());
    fixture.sent(row, owned_event_id!("$late")).await;

    assert!(fixture.row(&parent).await.is_none());
    let redaction = fixture.claimed(Lane::Aggregations).await;
    assert_eq!(redaction.kind, SendKind::Redaction);
    let request = must(QueuedRequest::of(&redaction));
    assert_eq!(
        request.target,
        Some(Target::Event(owned_event_id!("$late")))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_message_on_its_way_when_discarded_leaves_nothing_if_it_fails() {
    let fixture = Fixture::new("queue-discard-failed").await;
    let parent = fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    assert!(must(fixture.queue.discard(&parent).await));

    must(fixture.queue.mark_failed(row, SendFailure::Forbidden).await);

    let left = must(fixture.store.read(|tx| tx.all_sends()).await);
    assert!(left.is_empty(), "{left:?}");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_sent_message_taken_back_gets_redacted() {
    let fixture = Fixture::new("queue-discard-sent").await;
    let parent = fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    fixture.sent(row, owned_event_id!("$sent")).await;

    assert!(must(fixture.queue.discard(&parent).await));

    assert!(fixture.row(&parent).await.is_none());
    let redaction = fixture.claimed(Lane::Aggregations).await;
    let request = must(QueuedRequest::of(&redaction));
    assert_eq!(
        request.target,
        Some(Target::Event(owned_event_id!("$sent")))
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn retrying_puts_a_failed_message_back_at_its_place() {
    let fixture = Fixture::new("queue-retry").await;
    let first = fixture.message("first").await;
    let second = fixture.message("second").await;
    let row = fixture.claimed(Lane::Messages).await;
    must(fixture.queue.mark_failed(row, SendFailure::Refused).await);
    assert!(fixture.claim(Lane::Messages).await.is_none());

    assert!(must(fixture.queue.retry(&first).await));

    assert_eq!(fixture.claimed(Lane::Messages).await.txn_id, first);
    assert_eq!(
        fixture.row(&second).await.map(|row| row.stage),
        Some(SendStage::Queued)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn retrying_or_discarding_what_is_gone_says_so() {
    let fixture = Fixture::new("queue-gone").await;
    let txn_id: OwnedTransactionId = "gone".into();

    assert!(!must(fixture.queue.retry(&txn_id).await));
    assert!(!must(fixture.queue.discard(&txn_id).await));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn the_echoes_show_what_is_queued_and_not_what_was_taken_back() {
    let fixture = Fixture::new("queue-echoes").await;
    let shown = fixture.message("shown").await;
    let hidden = fixture.message("hidden").await;
    assert!(must(fixture.queue.discard(&hidden).await));

    let echoes = must(fixture.queue.local_echoes(room()).await);

    assert_eq!(echoes.len(), 1);
    assert_eq!(echoes[0].transaction_id, shown);
    assert_eq!(echoes[0].content, json!({ "body": "shown" }) as Value);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_the_user_waits_for_ends_with_the_outcome_of_its_row() {
    let fixture = Fixture::new("queue-outcome").await;
    let mut updates = fixture.queue.subscribe();
    let txn_id = fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    fixture.sent(row, owned_event_id!("$sent")).await;

    let outcome = must(fixture.queue.outcome(&mut updates, &txn_id).await);

    assert_eq!(outcome, SendOutcome::Sent(owned_event_id!("$sent")));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_paused_room_shows_until_its_last_row_goes_on() {
    let fixture = Fixture::new("queue-paused").await;
    fixture.message("hi").await;
    fixture
        .on(SendKind::Reaction, Target::Event(owned_event_id!("$x")))
        .await;
    let message = fixture.claimed(Lane::Messages).await;
    let reaction = fixture.claimed(Lane::Aggregations).await;

    fixture.queue.wait_for_server(&message).await;
    fixture.queue.wait_for_server(&reaction).await;
    assert!(fixture.queue.is_paused(room()));

    fixture.queue.stop_waiting(&[message.txn_id]);
    assert!(fixture.queue.is_paused(room()));
    fixture.queue.wake_waiting();
    assert!(!fixture.queue.is_paused(room()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_waits_for_the_server_starts_again_only_after_a_wake() {
    let fixture = Fixture::new("queue-waiting").await;
    let txn_id = fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    fixture.queue.wait_for_server(&row).await;

    assert!(fixture.claim(Lane::Messages).await.is_none());
    fixture.queue.wake_waiting();

    assert_eq!(fixture.claimed(Lane::Messages).await.txn_id, txn_id);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_row_isnt_woken_by_its_own_enqueue() {
    let fixture = Fixture::new("queue-waiting-own-enqueue").await;

    fixture.gets_no_answer_during(fixture.message("hi")).await;

    assert!(fixture.queue.is_paused(room()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_row_isnt_woken_by_its_own_retry() {
    let fixture = Fixture::new("queue-waiting-own-retry").await;
    let txn_id = fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    must(fixture.queue.mark_failed(row, SendFailure::Refused).await);

    fixture
        .gets_no_answer_during(fixture.queue.retry(&txn_id))
        .await;

    assert!(fixture.queue.is_paused(room()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_new_row_wakes_what_waited_before() {
    let fixture = Fixture::new("queue-waiting-new-row").await;
    fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    fixture.queue.wait_for_server(&row).await;

    fixture.message("more").await;

    assert!(!fixture.queue.is_paused(room()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_retry_wakes_what_waited_before() {
    let fixture = Fixture::new("queue-waiting-retry").await;
    let txn_id = fixture.message("hi").await;
    let target = Target::Event(owned_event_id!("$sent"));
    fixture.on(SendKind::Reaction, target).await;
    let message = fixture.claimed(Lane::Messages).await;
    must(
        fixture
            .queue
            .mark_failed(message, SendFailure::Refused)
            .await,
    );
    let reaction = fixture.claimed(Lane::Aggregations).await;
    fixture.queue.wait_for_server(&reaction).await;

    assert!(must(fixture.queue.retry(&txn_id).await));

    assert!(!fixture.queue.is_paused(room()));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_removal_that_didnt_start_is_just_called_off() {
    let fixture = Fixture::new("queue-removal-called-off").await;
    let removal = fixture.removal().await;

    fixture.put_reaction_back(&removal).await;

    assert!(fixture.row(&removal).await.is_none());
    assert!(fixture.claim(Lane::Aggregations).await.is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_removal_waiting_for_the_server_is_just_called_off() {
    let fixture = Fixture::new("queue-removal-waiting-called-off").await;
    let removal = fixture.removal().await;
    let row = fixture.claimed(Lane::Aggregations).await;
    fixture.queue.wait_for_server(&row).await;

    fixture.put_reaction_back(&removal).await;

    assert!(!fixture.queue.is_paused(room()));
    assert!(fixture.row(&removal).await.is_none());
    assert!(fixture.claim(Lane::Aggregations).await.is_none());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_removal_on_its_way_gets_its_reaction_put_back_after_it() {
    let fixture = Fixture::new("queue-removal-on-its-way").await;
    let removal = fixture.removal().await;
    let row = fixture.claimed(Lane::Aggregations).await;

    fixture.put_reaction_back(&removal).await;

    assert!(fixture.row(&removal).await.is_some());
    assert!(fixture.claim(Lane::Aggregations).await.is_none());
    fixture.sent(row, owned_event_id!("$redaction")).await;
    let reaction = fixture.claimed(Lane::Aggregations).await;
    assert_eq!(reaction.kind, SendKind::Reaction);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_row_taken_back_while_waiting_leaves_nothing_waiting() {
    let fixture = Fixture::new("queue-waiting-discard").await;
    let txn_id = fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    fixture.queue.wait_for_server(&row).await;

    assert!(must(fixture.queue.discard(&txn_id).await));

    assert!(!fixture.queue.is_paused(room()));
    assert_eq!(*fixture.queue.subscribe_to_waiting_rows().borrow(), 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn taking_back_a_sent_row_keeps_the_row_if_its_redaction_cant_be_written() {
    let fixture = Fixture::new("queue-discard-atomic").await;
    let mut updates = fixture.queue.subscribe();
    let txn_id = fixture.message("hi").await;
    let row = fixture.claimed(Lane::Messages).await;
    fixture.sent(row, owned_event_id!("$sent")).await;
    fixture.refuse_redactions();

    let refused = fixture.queue.discard(&txn_id).await;

    assert!(refused.is_err());
    fixture.accept_redactions();
    assert!(fixture.row(&txn_id).await.is_some());
    while let Ok(update) = updates.try_recv() {
        assert!(!matches!(update, SendUpdate::Gone { .. }));
    }
    assert!(must(fixture.queue.discard(&txn_id).await));
    assert!(fixture.row(&txn_id).await.is_none());
}

/// The room's row waits to be worked out and says the room was replaced,
/// which its state doesn't, so the queue's change has the row worked out and
/// written anew. Only then are the rooms that replaced it looked for, where
/// one can't be read. The message is queued all the same, and the row is
/// left as it was rather than half done: still waiting, with what it held.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_room_row_that_fails_to_refresh_stays_as_it_was_and_the_message_still_queues() {
    let fixture = Fixture::new("send-queue-row-fails").await;
    let mut row = new_room(room().to_owned());
    row.successor = Some(owned_room_id!("!replacement:localhost"));
    let stored = row.clone();
    must(
        fixture
            .store
            .write_replayable(move |tx| tx.put_room(&stored))
            .await,
    );
    row.stale = Staleness::Row;
    let before = must(fixture.store.read(|tx| tx.room(room())).await);
    assert_eq!(before, Some(row.clone()));
    fixture.change_schema(
        "CREATE TEMP TABLE unreadable AS SELECT * FROM rooms WHERE room_id = '!room:localhost';
         UPDATE unreadable SET room_id = 'no room id', successor = '!room:localhost';
         INSERT INTO rooms SELECT * FROM unreadable;",
    );

    let txn_id = fixture.message("hello").await;

    let queued = must(fixture.store.read(move |tx| tx.queued_send(&txn_id)).await);
    assert!(queued.is_some(), "the message isn't queued");
    let now = must(fixture.store.read(|tx| tx.room(room())).await);
    assert_eq!(now, Some(row));
}
