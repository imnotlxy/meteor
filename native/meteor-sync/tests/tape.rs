//! Recording and replaying connections.

mod common;

use common::{TestResult, answer, me, room, rooms_connection};
use meteor_sync::{
    Backoff, EarliestRetry, Recovery, RequestInput, StateScope, SyncFailure,
    tape::{ReplayStep, Tape, TapeConnection, TapeEntry, TapeError, WireRequest},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    time::{Duration, UNIX_EPOCH},
};

const CONTINUWUITY: &str = include_str!("tapes/continuwuity-rooms.jsonl");

fn body(pos: &str, count: u32) -> Value {
    json!({ "pos": pos, "lists": { "all_rooms": { "count": count } } })
}

/// Drives a real connection through a run with a bit of everything in it.
fn recorded_run() -> Result<Tape, Box<dyn std::error::Error>> {
    let mut tape = Tape::new(TapeConnection::Rooms { user_id: me() }, None);
    let mut connection = rooms_connection(None);
    let input = RequestInput::default();

    for (pos, count) in [("1", 120), ("2", 120), ("3", 120)] {
        let outgoing = connection.next_request(input.clone())?;
        tape.entries.push(TapeEntry::request(&input, &outgoing)?);
        let batch = connection.on_response(outgoing.token, answer(pos, count))?;
        tape.entries.push(TapeEntry::Response {
            body: body(pos, count),
        });
        connection.commit(batch.id())?;
        tape.entries.push(TapeEntry::Commit);
    }

    let quiet = RequestInput {
        quiet_for: Duration::from_secs(3600),
        ..RequestInput::default()
    };
    let outgoing = connection.next_request(quiet.clone())?;
    tape.entries.push(TapeEntry::request(&quiet, &outgoing)?);
    connection.cancel(outgoing.token)?;
    tape.entries.push(TapeEntry::Cancel);

    connection.open_room(&room(1));
    tape.entries.push(TapeEntry::OpenRoom { room_id: room(1) });
    connection.set_pinned_rooms(BTreeSet::from([room(2)]));
    tape.entries.push(TapeEntry::PinRooms {
        room_ids: BTreeSet::from([room(2)]),
    });

    let outgoing = connection.next_request(input.clone())?;
    tape.entries.push(TapeEntry::request(&input, &outgoing)?);
    let unreadable = SyncFailure::Malformed {
        detail: "not json".to_owned(),
    };
    connection.on_failure(outgoing.token, unreadable.clone())?;
    tape.entries.push(TapeEntry::Failure {
        failure: unreadable,
    });
    connection.on_reachable();
    tape.entries.push(TapeEntry::Reachable);

    let outgoing = connection.next_request(input.clone())?;
    tape.entries.push(TapeEntry::request(&input, &outgoing)?);
    let limited = SyncFailure::RateLimited {
        retry_after: Some(EarliestRetry::At(UNIX_EPOCH + Duration::from_secs(9))),
    };
    connection.on_failure(outgoing.token, limited.clone())?;
    tape.entries.push(TapeEntry::Failure { failure: limited });

    let outgoing = connection.next_request(input.clone())?;
    tape.entries.push(TapeEntry::request(&input, &outgoing)?);
    connection.on_failure(outgoing.token, SyncFailure::UnknownPos)?;
    tape.entries.push(TapeEntry::Failure {
        failure: SyncFailure::UnknownPos,
    });

    let outgoing = connection.next_request(input.clone())?;
    tape.entries.push(TapeEntry::request(&input, &outgoing)?);
    tape.entries.push(TapeEntry::Restart { pos: None });

    let mut connection = rooms_connection(None);
    let outgoing = connection.next_request(input.clone())?;
    tape.entries.push(TapeEntry::request(&input, &outgoing)?);
    tape.entries.push(TapeEntry::Cancel);
    Ok(tape)
}

fn fingerprint(steps: &[ReplayStep]) -> String {
    format!("{steps:?}")
}

#[test]
fn a_tape_replays_the_same_every_time() -> TestResult {
    let tape = recorded_run()?;
    assert_eq!(fingerprint(&tape.replay()?), fingerprint(&tape.replay()?));
    Ok(())
}

#[test]
fn a_tape_survives_its_format() -> TestResult {
    let tape = recorded_run()?;

    let read_back = Tape::parse(&tape.to_lines()?)?;

    assert_eq!(read_back, tape);
    assert_eq!(
        fingerprint(&read_back.replay()?),
        fingerprint(&tape.replay()?)
    );
    Ok(())
}

#[test]
fn a_replay_gives_the_recoveries_of_the_run() -> TestResult {
    let recoveries: Vec<Recovery> = recorded_run()?
        .replay()?
        .into_iter()
        .filter_map(|step| match step {
            ReplayStep::Recovery(recovery) => Some(recovery),
            _ => None,
        })
        .collect();

    assert_eq!(
        recoveries,
        [
            Recovery::Offline,
            Recovery::Retry(Backoff {
                attempt: 0,
                delay: Duration::from_secs(1),
                earliest: Some(EarliestRetry::At(UNIX_EPOCH + Duration::from_secs(9))),
            }),
            Recovery::ResetConnection,
        ]
    );
    Ok(())
}

#[test]
fn a_changed_engine_is_caught_at_the_request_it_changed() -> TestResult {
    let mut tape = recorded_run()?;
    let Some(TapeEntry::Request {
        sent: Some(WireRequest { body, .. }),
        ..
    }) = tape.entries.get_mut(3)
    else {
        panic!("the second request is at 3");
    };
    body["lists"]["all_rooms"]["timeline_limit"] = json!(2);

    assert!(matches!(
        tape.replay(),
        Err(TapeError::Diverged { entry: 3, .. })
    ));
    Ok(())
}

#[test]
fn a_tape_out_of_order_is_refused() {
    let mut tape = Tape::new(TapeConnection::E2ee, None);
    tape.entries.push(TapeEntry::Commit);

    assert!(matches!(
        tape.replay(),
        Err(TapeError::OutOfOrder { entry: 0 })
    ));
}

#[test]
fn a_tape_of_another_version_is_refused() {
    let text = r#"{"version":999,"connection":{"kind":"e2ee"},"pos":null}"#;
    assert!(matches!(
        Tape::parse(text),
        Err(TapeError::UnsupportedVersion(999))
    ));
}

#[test]
fn a_tape_entry_that_is_no_response_is_refused() {
    let mut tape = Tape::new(TapeConnection::E2ee, None);
    tape.entries.push(TapeEntry::Request {
        to_device_since: None,
        quiet_for_ms: 0,
        sent: None,
    });
    tape.entries.push(TapeEntry::Response {
        body: json!({ "no": "pos" }),
    });

    assert!(matches!(
        tape.replay(),
        Err(TapeError::Unreadable { entry: 1, .. })
    ));
}

#[test]
fn the_engine_still_asks_a_real_server_what_it_asked_when_recorded() -> TestResult {
    let tape = Tape::parse(CONTINUWUITY)?;

    let steps = tape.replay()?;

    let batches: Vec<_> = steps
        .iter()
        .filter_map(|step| match step {
            ReplayStep::Batch(batch) => Some(batch),
            _ => None,
        })
        .collect();
    let first = batches.first().ok_or("no batch")?;
    assert!(first.new_session);
    assert_eq!(first.list_count, Some(7));
    assert_eq!(first.rooms.len(), 7);
    let mine = |batch: &meteor_sync::SyncBatch| {
        batch
            .rooms
            .values()
            .filter_map(|room| room.room.as_ref())
            .flat_map(|room| &room.required_state)
            .filter_map(|event| event.get_field::<String>("state_key").ok().flatten())
            .filter(|state_key| state_key == "@tpl1:localhost")
            .count()
    };
    assert_eq!(
        mine(first),
        7,
        "every room came with the membership of the user, asked for by name"
    );
    Ok(())
}

#[test]
fn a_real_server_sends_the_rooms_of_a_new_session_whole() -> TestResult {
    let steps = Tape::parse(CONTINUWUITY)?.replay()?;

    let first = steps.iter().find_map(|step| match step {
        ReplayStep::Batch(batch) => Some(batch),
        _ => None,
    });
    let Some(first) = first else {
        panic!("the tape has no batch");
    };
    assert_eq!(first.rooms.len(), 7);
    for room in first.rooms.values() {
        let scope = room.state.as_ref().map(|coverage| coverage.scope);
        assert_eq!(scope, Some(StateScope::Whole));
    }
    Ok(())
}
