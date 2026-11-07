use super::{Lane, QueuedRequest, SendFailure, Target, ready_rows};
use crate::send::LocalEcho;
use meteor_store::{SendKind, SendRow, SendStage};
use ruma::{MilliSecondsSinceUnixEpoch, TransactionId, owned_event_id, owned_room_id, uint};
use serde_json::json;
use std::collections::HashSet;

fn row(seq: i64, kind: SendKind, stage: SendStage) -> SendRow {
    SendRow {
        txn_id: format!("t{seq}").into(),
        room_id: owned_room_id!("!r:s"),
        seq,
        kind,
        payload: Vec::new(),
        stage,
        error: None,
        queued_at: MilliSecondsSinceUnixEpoch(uint!(1)),
    }
}

fn next(rows: &[SendRow], lane: Lane, waiting: &[i64]) -> Option<i64> {
    let ready = ready(rows, waiting);
    let of_lane = ready.iter().find(|seq| {
        let row = rows.iter().find(|row| row.seq == **seq);
        row.is_some_and(|row| Lane::of(row.kind) == lane)
    });
    of_lane.copied()
}

fn ready(rows: &[SendRow], stuck: &[i64]) -> Vec<i64> {
    let stuck: HashSet<_> = stuck.iter().copied().collect();
    let ready = ready_rows(rows, |row| stuck.contains(&row.seq));
    ready.into_iter().map(|row| row.seq).collect()
}

fn reaction(seq: i64, target: &str, key: &str) -> SendRow {
    let content = json!({ "m.relates_to": { "key": key } });
    let request =
        QueuedRequest::new("m.reaction", content).acting_on(Target::Pending(target.into()));
    let mut row = row(seq, SendKind::Reaction, SendStage::Queued);
    row.payload = request.encoded().unwrap_or_default();
    row
}

#[test]
fn independent_aggregations_start_together() {
    let rows = [
        reaction(1, "a", "x"),
        reaction(2, "b", "x"),
        reaction(3, "a", "y"),
    ];
    assert_eq!(ready(&rows, &[]), [1, 2, 3]);
}

#[test]
fn one_stuck_aggregation_leaves_the_others_going() {
    let rows = [reaction(1, "a", "x"), reaction(2, "b", "x")];
    assert_eq!(ready(&rows, &[1]), [2]);
}

#[test]
fn aggregations_of_the_same_thing_keep_their_order() {
    let rows = [reaction(1, "a", "x"), reaction(2, "a", "x")];
    assert_eq!(ready(&rows, &[]), [1]);
    assert_eq!(ready(&rows, &[1]), Vec::<i64>::new());
}

#[test]
fn a_failed_message_holds_up_the_messages_behind_it() {
    let rows = [
        row(1, SendKind::Message, SendStage::Failed),
        row(2, SendKind::Message, SendStage::Queued),
    ];
    assert_eq!(next(&rows, Lane::Messages, &[]), None);
}

#[test]
fn a_failed_aggregation_holds_up_no_message() {
    let rows = [
        row(1, SendKind::Reaction, SendStage::Failed),
        row(2, SendKind::Message, SendStage::Queued),
    ];
    assert_eq!(next(&rows, Lane::Messages, &[]), Some(2));
}

fn large(seq: i64, kind: SendKind, stage: SendStage) -> SendRow {
    let request = QueuedRequest::new("", json!({})).traveling_alone(true);
    SendRow {
        payload: request.encoded().unwrap_or_default(),
        ..row(seq, kind, stage)
    }
}

#[test]
fn an_echo_tells_whether_it_goes_out_in_line() {
    let place = |row: SendRow| LocalEcho::of(&row).map(|echo| echo.place_in_line);
    let readable = |seq, kind| SendRow {
        payload: QueuedRequest::new("", json!({}))
            .encoded()
            .unwrap_or_default(),
        ..row(seq, kind, SendStage::Queued)
    };
    assert_eq!(place(readable(4, SendKind::Message)), Some(Some(4)));
    assert_eq!(place(readable(5, SendKind::Reaction)), Some(None));
    assert_eq!(
        place(large(6, SendKind::Message, SendStage::Queued)),
        Some(None)
    );
}

#[test]
fn large_uploads_of_one_room_start_together() {
    let rows = [
        large(1, SendKind::Upload, SendStage::Queued),
        large(2, SendKind::Upload, SendStage::Queued),
    ];
    assert_eq!(ready(&rows, &[]), [1, 2]);
}

#[test]
fn a_large_upload_holds_up_no_message_behind_it() {
    let rows = [
        large(1, SendKind::Upload, SendStage::Queued),
        large(2, SendKind::Message, SendStage::Queued),
        row(3, SendKind::Message, SendStage::Queued),
    ];
    assert_eq!(ready(&rows, &[2]), [3, 1]);
}

#[test]
fn a_failed_large_message_holds_up_no_message_behind_it() {
    let rows = [
        large(1, SendKind::Message, SendStage::Failed),
        row(2, SendKind::Message, SendStage::Queued),
    ];
    assert_eq!(ready(&rows, &[]), [2]);
}

#[test]
fn a_small_upload_keeps_its_place_among_the_messages() {
    let rows = [
        row(1, SendKind::Upload, SendStage::Failed),
        row(2, SendKind::Message, SendStage::Queued),
    ];
    assert_eq!(ready(&rows, &[]), Vec::<i64>::new());
}

#[test]
fn a_failed_aggregation_holds_up_no_other_aggregation() {
    let rows = [
        row(1, SendKind::Reaction, SendStage::Failed),
        row(2, SendKind::Redaction, SendStage::Queued),
    ];
    assert_eq!(next(&rows, Lane::Aggregations, &[]), Some(2));
}

#[test]
fn a_failed_message_holds_up_no_aggregation() {
    let rows = [
        row(1, SendKind::Message, SendStage::Failed),
        row(2, SendKind::Edit, SendStage::Queued),
    ];
    assert_eq!(next(&rows, Lane::Aggregations, &[]), Some(2));
}

#[test]
fn what_waits_for_a_parent_stays_until_that_is_done() {
    let rows = [
        row(1, SendKind::Reaction, SendStage::Queued),
        row(2, SendKind::Reaction, SendStage::Queued),
    ];
    assert_eq!(next(&rows, Lane::Aggregations, &[1]), Some(2));
    let messages = [row(1, SendKind::Message, SendStage::Queued)];
    assert_eq!(next(&messages, Lane::Messages, &[1]), None);
}

#[test]
fn sent_rows_are_passed_over() {
    let rows = [
        row(1, SendKind::Message, SendStage::Sent),
        row(2, SendKind::Message, SendStage::Queued),
    ];
    assert_eq!(next(&rows, Lane::Messages, &[]), Some(2));
}

#[test]
fn an_upload_keeps_its_place_among_the_messages() {
    let rows = [
        row(1, SendKind::Upload, SendStage::Queued),
        row(2, SendKind::Message, SendStage::Queued),
    ];
    assert_eq!(next(&rows, Lane::Messages, &[2]), Some(1));
}

#[test]
fn a_request_reads_back_as_it_went_in() -> Result<(), serde_json::Error> {
    let request = QueuedRequest::new("m.reaction", json!({ "a": 1 }))
        .acting_on(Target::Pending(TransactionId::new()));
    let mut stored = row(1, SendKind::Reaction, SendStage::Queued);
    stored.payload = request.encoded()?;
    assert_eq!(QueuedRequest::of(&stored)?, request);
    let event =
        QueuedRequest::new("m.reaction", json!({})).acting_on(Target::Event(owned_event_id!("$e")));
    assert_eq!(event.target_event(), Some(&owned_event_id!("$e")));
    assert_eq!(request.target_event(), None);
    Ok(())
}

#[test]
fn an_unreadable_failure_is_a_refusal() {
    let mut failed = row(1, SendKind::Message, SendStage::Failed);
    failed.error = Some(b"not json".to_vec());
    assert_eq!(SendFailure::of(&failed), SendFailure::Refused);
    failed.error = Some(SendFailure::TooLarge.encoded());
    assert_eq!(SendFailure::of(&failed), SendFailure::TooLarge);
}
