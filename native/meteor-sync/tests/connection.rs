//! The exchange protocol of a connection.

mod common;

use common::{
    TestResult, answer, e2ee_connection, list_range, room, rooms_connection, some_room, some_user,
    turn,
};
use meteor_sync::{
    ALL_ROOMS_LIST, Backoff, Busy, Connection, EarliestRetry, Generation, MAX_OPENED_ROOMS,
    NETWORK_TIMEOUT, POLL_TIMEOUT, PUSH_KEYS_CONNECTION, PUSH_ROOM_CONNECTION,
    RING_WATCH_CONNECTION, Recovery, RequestInput, SHARE_ROOMS_CONNECTION, Stale, SyncFailure,
};
use ruma::{
    api::{
        client::sync::sync_events::v5,
        error::{
            Error, ErrorBody, ErrorKind, LimitExceededErrorData, RetryAfter, StandardErrorBody,
        },
    },
    serde::Raw,
};
use serde_json::json;
use std::{
    collections::BTreeSet,
    time::{Duration, UNIX_EPOCH},
};

const UNAVAILABLE: SyncFailure = SyncFailure::Unavailable { status: 503 };

fn rejected() -> SyncFailure {
    SyncFailure::Rejected {
        status: 400,
        errcode: Some("M_INVALID_PARAM".to_owned()),
    }
}

fn malformed() -> SyncFailure {
    SyncFailure::Malformed {
        detail: "expected value at line 1".to_owned(),
    }
}

fn e2ee_input(since: &str) -> RequestInput {
    RequestInput {
        to_device_since: Some(since.to_owned()),
        ..RequestInput::default()
    }
}

#[test]
fn only_one_request_goes_at_a_time_until_its_batch_is_settled() -> TestResult {
    let mut connection = rooms_connection(None);

    let outgoing = connection.next_request(RequestInput::default())?;
    assert_eq!(
        connection.next_request(RequestInput::default()).err(),
        Some(Busy::AwaitingAnswer(outgoing.token))
    );

    let batch = connection.on_response(outgoing.token, answer("1", 3))?;
    assert_eq!(
        connection.next_request(RequestInput::default()).err(),
        Some(Busy::AwaitingCommit(batch.id()))
    );

    connection.commit(batch.id())?;
    assert!(connection.next_request(RequestInput::default()).is_ok());
    Ok(())
}

#[test]
fn the_position_moves_only_on_commit() -> TestResult {
    let mut connection = rooms_connection(Some("old"));

    let outgoing = connection.next_request(RequestInput::default())?;
    assert_eq!(outgoing.request.pos.as_deref(), Some("old"));
    let batch = connection.on_response(outgoing.token, answer("new", 3))?;
    assert_eq!(batch.pos, "new");
    assert_eq!(connection.pos(), Some("old"));

    connection.commit(batch.id())?;
    assert_eq!(connection.pos(), Some("new"));
    Ok(())
}

#[test]
fn a_crash_before_commit_repeats_the_position_and_gets_the_same_batch() -> TestResult {
    let stored = Some("stored");
    let mut before_crash = rooms_connection(stored);
    let outgoing = before_crash.next_request(RequestInput::default())?;
    let lost = before_crash.on_response(outgoing.token, answer("next", 3))?;
    drop(before_crash);

    let mut after_crash = rooms_connection(stored);
    let repeated = after_crash.next_request(RequestInput::default())?;
    let batch = after_crash.on_response(repeated.token, answer("next", 3))?;

    assert_eq!(repeated.request.pos, outgoing.request.pos);
    assert_eq!(
        common::wire(&repeated)?,
        common::wire(&outgoing)?,
        "the request itself is the same"
    );
    assert_eq!(batch.pos, lost.pos);
    assert_eq!(batch.list_count, lost.list_count);
    Ok(())
}

#[test]
fn a_batch_that_could_not_be_stored_is_asked_for_again() -> TestResult {
    let mut connection = rooms_connection(None);
    turn(&mut connection, answer("old", 300))?;
    let outgoing = connection.next_request(RequestInput::default())?;
    let batch = connection.on_response(outgoing.token, answer("new", 300))?;

    let recovery = connection.abandon(batch.id())?;

    assert_eq!(
        recovery,
        Recovery::Retry(Backoff {
            attempt: 0,
            delay: Duration::from_secs(1),
            earliest: None,
        })
    );
    assert_eq!(connection.commit(batch.id()), Err(Stale));
    let next = connection.next_request(RequestInput::default())?;
    assert_eq!(next.request.pos.as_deref(), Some("old"));
    assert_eq!(list_range(&next), Some((0, 19)));
    Ok(())
}

#[test]
fn an_answer_to_a_cancelled_request_is_dropped() -> TestResult {
    let mut connection = rooms_connection(Some("old"));
    let cancelled = connection.next_request(RequestInput::default())?;
    connection.cancel(cancelled.token)?;

    assert!(matches!(
        connection.on_response(cancelled.token, answer("late", 3)),
        Err(Stale)
    ));
    assert_eq!(
        connection.on_failure(cancelled.token, SyncFailure::UnknownPos),
        Err(Stale)
    );
    assert_eq!(connection.pos(), Some("old"));

    let next = connection.next_request(RequestInput::default())?;
    assert!(matches!(
        connection.on_response(cancelled.token, answer("late", 3)),
        Err(Stale)
    ));
    assert!(connection.on_response(next.token, answer("new", 3)).is_ok());
    Ok(())
}

#[test]
fn an_unknown_position_resets_only_its_own_connection() -> TestResult {
    let mut rooms = rooms_connection(Some("rooms-pos"));
    let mut e2ee = e2ee_connection(Some("e2ee-pos"));
    let e2ee_request = e2ee.next_request(e2ee_input("token"))?;
    turn(&mut rooms, answer("rooms-2", 7))?;
    turn(&mut rooms, answer("rooms-3", 7))?;

    let failed = rooms.next_request(RequestInput::default())?;
    let recovery = rooms.on_failure(failed.token, SyncFailure::UnknownPos)?;

    assert_eq!(recovery, Recovery::ResetConnection);
    assert_eq!(rooms.pos(), None);
    let restarted = rooms.next_request(RequestInput::default())?;
    assert!(restarted.starts_new_session());
    assert_eq!(list_range(&restarted), Some((0, 19)));

    let batch = e2ee.on_response(e2ee_request.token, v5::Response::new("e2ee-2".to_owned()))?;
    e2ee.commit(batch.id())?;
    assert_eq!(e2ee.pos(), Some("e2ee-2"));
    Ok(())
}

#[test]
fn a_reset_forgets_the_size_of_the_list() -> TestResult {
    let mut connection = rooms_connection(None);
    turn(&mut connection, answer("1", 7))?;
    let failed = connection.next_request(RequestInput::default())?;
    connection.on_failure(failed.token, SyncFailure::UnknownPos)?;

    let restarted = connection.next_request(RequestInput::default())?;
    let batch = connection.on_response(restarted.token, v5::Response::new("2".to_owned()))?;
    connection.commit(batch.id())?;

    let grown = connection.next_request(RequestInput::default())?;
    assert_eq!(list_range(&grown), Some((0, 99)));
    Ok(())
}

#[test]
fn a_request_at_once_is_given_only_as_long_as_the_network_takes() -> TestResult {
    let mut e2ee = e2ee_connection(Some("e2ee-pos"));

    let outgoing = e2ee.next_request(e2ee_input("token"))?.at_once();

    assert_eq!(outgoing.request.timeout, Some(Duration::ZERO));
    assert_eq!(outgoing.deadline, NETWORK_TIMEOUT);
    Ok(())
}

#[test]
fn a_reset_e2ee_connection_keeps_the_to_device_token_of_the_caller() -> TestResult {
    let mut connection = e2ee_connection(Some("pos"));
    let failed = connection.next_request(e2ee_input("token"))?;
    assert!(!failed.starts_new_session());
    connection.on_failure(failed.token, SyncFailure::UnknownPos)?;

    let restarted = connection.next_request(e2ee_input("token"))?;

    assert!(restarted.starts_new_session());
    assert_eq!(restarted.request.pos, None);
    assert_eq!(
        restarted.request.extensions.to_device.since.as_deref(),
        Some("token")
    );
    Ok(())
}

#[test]
fn a_new_e2ee_connection_says_it_starts_a_new_session() -> TestResult {
    let outgoing = e2ee_connection(None).next_request(RequestInput::default())?;
    assert!(outgoing.starts_new_session());
    Ok(())
}

/// Fails the next request with `failure`, then has the server prove reachable.
fn refused(connection: &mut Connection, failure: SyncFailure) -> Result<Recovery, Stale> {
    let Ok(outgoing) = connection.next_request(RequestInput::default()) else {
        panic!("no request to fail");
    };
    let recovery = connection.on_failure(outgoing.token, failure)?;
    connection.on_reachable();
    Ok(recovery)
}

fn every_failure_but_the_unknown_position() -> Vec<SyncFailure> {
    vec![
        SyncFailure::Transport,
        UNAVAILABLE,
        rejected(),
        malformed(),
        SyncFailure::RateLimited { retry_after: None },
        SyncFailure::InvalidSession,
    ]
}

#[test]
fn no_other_failure_gives_the_position_up() -> TestResult {
    for failure in every_failure_but_the_unknown_position() {
        let mut connection = e2ee_connection(Some("pos"));
        for _ in 0..50 {
            let recovery = refused(&mut connection, failure.clone())?;
            assert_ne!(recovery, Recovery::ResetConnection, "{failure:?}");
            assert_eq!(connection.pos(), Some("pos"), "{failure:?}");
        }

        let next = connection.next_request(RequestInput::default())?;
        assert_eq!(next.request.pos.as_deref(), Some("pos"), "{failure:?}");
    }
    Ok(())
}

const INTERNAL_ERROR: SyncFailure = SyncFailure::Unavailable { status: 500 };

#[test]
fn an_internal_error_at_the_e2ee_position_starts_a_new_session() -> TestResult {
    let mut connection = e2ee_connection(Some("pos"));
    let failed = connection.next_request(e2ee_input("token"))?;

    let recovery = connection.on_failure(failed.token, INTERNAL_ERROR)?;

    assert_eq!(recovery, Recovery::ResetConnection);
    assert_eq!(connection.pos(), None);
    let restarted = connection.next_request(e2ee_input("token"))?;
    assert!(restarted.starts_new_session());
    assert_eq!(
        restarted.request.extensions.to_device.since.as_deref(),
        Some("token")
    );
    Ok(())
}

#[test]
fn a_gateway_or_overload_error_keeps_the_e2ee_position() -> TestResult {
    for status in [502, 503, 504] {
        let failure = SyncFailure::Unavailable { status };
        let mut connection = e2ee_connection(Some("pos"));
        for _ in 0..5 {
            let recovery = refused(&mut connection, failure.clone())?;
            assert!(
                matches!(recovery, Recovery::Retry(_)),
                "{status}: {recovery:?}"
            );
            assert_eq!(connection.pos(), Some("pos"), "{status}");
        }
    }
    Ok(())
}

#[test]
fn an_internal_error_keeps_the_room_list_position() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));
    for _ in 0..5 {
        let recovery = refused(&mut connection, INTERNAL_ERROR)?;
        assert!(matches!(recovery, Recovery::Retry(_)), "{recovery:?}");
        assert_eq!(connection.pos(), Some("pos"));
    }
    let next = connection.next_request(RequestInput::default())?;
    assert_eq!(next.request.pos.as_deref(), Some("pos"));
    Ok(())
}

#[test]
fn an_internal_error_to_a_new_e2ee_session_is_retried_rather_than_reset() -> TestResult {
    let mut connection = e2ee_connection(Some("pos"));
    assert_eq!(
        refused(&mut connection, INTERNAL_ERROR)?,
        Recovery::ResetConnection
    );

    let mut delays = Vec::new();
    for _ in 0..3 {
        match refused(&mut connection, INTERNAL_ERROR)? {
            Recovery::Retry(backoff) => delays.push(backoff.delay.as_secs()),
            other => panic!("{other:?}"),
        }
    }

    assert_eq!(delays, [1, 2, 4]);
    assert!(connection.keeps_failing());
    Ok(())
}

#[test]
fn a_server_that_cannot_answer_is_retried_with_a_growing_delay() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));

    let mut delays = Vec::new();
    for _ in 0..3 {
        match refused(&mut connection, UNAVAILABLE)? {
            Recovery::Retry(backoff) => delays.push(backoff.delay.as_secs()),
            other => panic!("{other:?}"),
        }
    }

    assert_eq!(delays, [1, 2, 4]);
    Ok(())
}

#[test]
fn a_rejected_request_is_left_to_the_runtime_with_its_reason() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));
    assert_eq!(connection.last_failure(), None);

    let outgoing = connection.next_request(RequestInput::default())?;
    let recovery = connection.on_failure(outgoing.token, rejected())?;

    assert!(matches!(recovery, Recovery::Rejected(_)), "{recovery:?}");
    assert_eq!(connection.last_failure(), Some(&rejected()));
    Ok(())
}

#[test]
fn an_unreadable_answer_keeps_what_was_wrong_with_it() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));

    let outgoing = connection.next_request(RequestInput::default())?;
    let recovery = connection.on_failure(outgoing.token, malformed())?;

    assert_eq!(recovery, Recovery::Offline);
    assert_eq!(connection.last_failure(), Some(&malformed()));
    Ok(())
}

#[test]
fn a_server_that_answers_needs_no_probe_to_count_as_reachable() -> TestResult {
    for failure in [UNAVAILABLE, rejected()] {
        let mut connection = rooms_connection(Some("pos"));
        for _ in 0..2 {
            let outgoing = connection.next_request(RequestInput::default())?;
            connection.on_failure(outgoing.token, failure.clone())?;
        }
        assert!(connection.keeps_failing(), "{failure:?}");
    }
    Ok(())
}

#[test]
fn an_outage_does_not_count_as_failing_against_a_reachable_server() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));

    for _ in 0..50 {
        let outgoing = connection.next_request(RequestInput::default())?;
        assert_eq!(
            connection.on_failure(outgoing.token, SyncFailure::Transport)?,
            Recovery::Offline
        );
    }

    assert!(!connection.keeps_failing());
    Ok(())
}

#[test]
fn a_committed_batch_clears_the_failures() -> TestResult {
    let mut connection = e2ee_connection(Some("pos"));
    refused(&mut connection, UNAVAILABLE)?;
    refused(&mut connection, UNAVAILABLE)?;
    assert!(connection.keeps_failing());

    turn(&mut connection, v5::Response::new("next".to_owned()))?;

    assert!(!connection.keeps_failing());
    assert_eq!(connection.last_failure(), None);
    assert_eq!(
        refused(&mut connection, UNAVAILABLE)?,
        Recovery::Retry(Backoff {
            attempt: 0,
            delay: Duration::from_secs(1),
            earliest: None,
        })
    );
    Ok(())
}

#[test]
fn a_batch_set_aside_moves_no_position_and_clears_no_failure() -> TestResult {
    let mut connection = e2ee_connection(Some("pos"));
    let first = refused(&mut connection, UNAVAILABLE)?;
    let outgoing = connection.next_request(e2ee_input("token"))?;
    let batch = connection.on_response(outgoing.token, v5::Response::new("next".to_owned()))?;

    connection.set_aside(batch.id())?;

    assert_eq!(connection.pos(), Some("pos"));
    assert_eq!(connection.set_aside(batch.id()), Err(Stale));
    let second = refused(&mut connection, UNAVAILABLE)?;
    let delays = [first, second].map(|recovery| match recovery {
        Recovery::Retry(backoff) => Some(backoff.delay),
        _ => None,
    });
    assert_eq!(
        delays,
        [Some(Duration::from_secs(1)), Some(Duration::from_secs(2))]
    );
    Ok(())
}

fn progress(connection: &Connection) -> (Option<String>, bool, bool) {
    let pos = connection.pos().map(str::to_owned);
    (pos, connection.is_running(), connection.has_whole_list())
}

#[test]
fn setting_aside_lets_go_of_nothing_but_the_batch_that_awaits_its_commit() -> TestResult {
    let grown_window = Some((0, 199));
    let connections = [
        (rooms_connection(None), grown_window),
        (e2ee_connection(Some("pos")), None),
    ];
    for (mut connection, window) in connections {
        turn(&mut connection, answer("older", 300))?;
        let (_, settled) = turn(&mut connection, answer("old", 300))?;
        let before = progress(&connection);
        assert_eq!(connection.is_running(), window.is_some());

        assert_eq!(connection.set_aside(settled.id()), Err(Stale), "idle");
        let outgoing = connection.next_request(RequestInput::default())?;
        assert_eq!(list_range(&outgoing), window);

        assert_eq!(connection.set_aside(settled.id()), Err(Stale), "asked");
        assert_eq!(
            connection.next_request(RequestInput::default()).err(),
            Some(Busy::AwaitingAnswer(outgoing.token))
        );
        let batch = connection.on_response(outgoing.token, answer("new", 300))?;

        assert_eq!(connection.set_aside(settled.id()), Err(Stale), "answered");
        assert_eq!(
            connection.next_request(RequestInput::default()).err(),
            Some(Busy::AwaitingCommit(batch.id()))
        );
        assert_eq!(progress(&connection), before);

        connection.set_aside(batch.id())?;

        assert_eq!(progress(&connection), before);
        let next = connection.next_request(RequestInput::default())?;
        assert_eq!(next.request.pos.as_deref(), Some("old"));
        assert_eq!(list_range(&next), window);
    }
    Ok(())
}

#[test]
fn sync_failing_against_a_reachable_server_counts_as_lasting_whatever_the_failure() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));

    refused(&mut connection, SyncFailure::Transport)?;
    assert!(!connection.keeps_failing());
    refused(&mut connection, SyncFailure::Transport)?;

    assert!(connection.keeps_failing());
    assert_eq!(connection.pos(), Some("pos"));
    Ok(())
}

#[test]
fn an_invalid_session_is_left_to_the_account() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));
    let outgoing = connection.next_request(RequestInput::default())?;

    assert_eq!(
        connection.on_failure(outgoing.token, SyncFailure::InvalidSession)?,
        Recovery::SessionInvalid
    );
    assert_eq!(connection.pos(), Some("pos"));
    Ok(())
}

#[test]
fn rate_limits_back_off_in_short_bounded_steps() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));
    let limited = SyncFailure::RateLimited { retry_after: None };

    let mut delays = Vec::new();
    for _ in 0..6 {
        let outgoing = connection.next_request(RequestInput::default())?;
        match connection.on_failure(outgoing.token, limited.clone())? {
            Recovery::Retry(backoff) => delays.push(backoff.delay.as_secs()),
            other => panic!("{other:?}"),
        }
    }

    assert_eq!(delays, [1, 2, 4, 8, 10, 10]);
    Ok(())
}

#[test]
fn what_the_server_demands_reaches_the_runtime_untouched() -> TestResult {
    let date = UNIX_EPOCH + Duration::from_secs(4_000_000_000);
    for earliest in [
        EarliestRetry::After(Duration::from_secs(3)),
        EarliestRetry::After(Duration::from_secs(3600)),
        EarliestRetry::At(date),
    ] {
        let mut connection = rooms_connection(Some("pos"));
        let outgoing = connection.next_request(RequestInput::default())?;
        let failure = SyncFailure::RateLimited {
            retry_after: Some(earliest),
        };

        assert_eq!(
            connection.on_failure(outgoing.token, failure)?,
            Recovery::Retry(Backoff {
                attempt: 0,
                delay: Duration::from_secs(1),
                earliest: Some(earliest),
            })
        );
    }
    Ok(())
}

#[test]
fn a_demand_of_the_server_does_not_outlive_its_retry() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));
    let outgoing = connection.next_request(RequestInput::default())?;
    let failure = SyncFailure::RateLimited {
        retry_after: Some(EarliestRetry::After(Duration::from_secs(3600))),
    };
    connection.on_failure(outgoing.token, failure)?;

    let outgoing = connection.next_request(RequestInput::default())?;
    let recovery = connection.on_failure(outgoing.token, UNAVAILABLE)?;

    assert!(
        matches!(recovery, Recovery::Retry(Backoff { earliest: None, .. })),
        "{recovery:?}"
    );
    Ok(())
}

#[test]
fn stopping_needs_no_wait_to_be_over() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));
    let outgoing = connection.next_request(RequestInput::default())?;
    let failure = SyncFailure::RateLimited {
        retry_after: Some(EarliestRetry::After(Duration::from_secs(3600))),
    };
    connection.on_failure(outgoing.token, failure)?;

    connection.stop();

    assert!(connection.next_request(RequestInput::default()).is_ok());
    Ok(())
}

fn error_answer(status: http::StatusCode, kind: ErrorKind) -> Error {
    Error::new(
        status,
        ErrorBody::Standard(StandardErrorBody::new(kind, "any text at all".to_owned())),
    )
}

#[test]
fn error_answers_are_told_apart_by_their_kind() {
    let date = UNIX_EPOCH + Duration::from_secs(4_000_000_000);
    let limited = |retry_after| {
        let mut limited = LimitExceededErrorData::new();
        limited.retry_after = Some(retry_after);
        error_answer(
            http::StatusCode::TOO_MANY_REQUESTS,
            ErrorKind::LimitExceeded(limited),
        )
    };
    let cases = [
        (
            error_answer(http::StatusCode::BAD_REQUEST, ErrorKind::UnknownPos),
            SyncFailure::UnknownPos,
        ),
        (
            error_answer(
                http::StatusCode::UNAUTHORIZED,
                ErrorKind::UnknownToken(ruma::api::error::UnknownTokenErrorData::new()),
            ),
            SyncFailure::InvalidSession,
        ),
        (
            limited(RetryAfter::Delay(Duration::from_secs(2))),
            SyncFailure::RateLimited {
                retry_after: Some(EarliestRetry::After(Duration::from_secs(2))),
            },
        ),
        (
            limited(RetryAfter::DateTime(date)),
            SyncFailure::RateLimited {
                retry_after: Some(EarliestRetry::At(date)),
            },
        ),
        (
            error_answer(http::StatusCode::TOO_MANY_REQUESTS, ErrorKind::Unknown),
            SyncFailure::RateLimited { retry_after: None },
        ),
        (
            error_answer(http::StatusCode::INTERNAL_SERVER_ERROR, ErrorKind::Unknown),
            SyncFailure::Unavailable { status: 500 },
        ),
        (
            error_answer(http::StatusCode::REQUEST_TIMEOUT, ErrorKind::Unknown),
            SyncFailure::Unavailable { status: 408 },
        ),
        (
            error_answer(http::StatusCode::BAD_REQUEST, ErrorKind::Unrecognized),
            SyncFailure::Rejected {
                status: 400,
                errcode: Some("M_UNRECOGNIZED".to_owned()),
            },
        ),
    ];

    for (error, failure) in cases {
        assert_eq!(SyncFailure::from_error(&error), failure);
    }
}

#[test]
fn opened_rooms_stay_subscribed_up_to_the_limit_most_recent_first() -> TestResult {
    let mut connection = rooms_connection(None);
    for n in 0..=MAX_OPENED_ROOMS {
        connection.open_room(&room(n));
    }

    let outgoing = connection.next_request(RequestInput::default())?;

    let subscribed: BTreeSet<_> = outgoing.request.room_subscriptions.into_keys().collect();
    let expected: BTreeSet<_> = (1..=MAX_OPENED_ROOMS).map(room).collect();
    assert_eq!(subscribed, expected);
    Ok(())
}

#[test]
fn opening_a_room_again_takes_no_second_place() -> TestResult {
    let mut connection = rooms_connection(None);
    for n in 0..MAX_OPENED_ROOMS {
        connection.open_room(&room(n));
    }

    connection.open_room(&room(1));

    let outgoing = connection.next_request(RequestInput::default())?;
    let subscribed: BTreeSet<_> = outgoing.request.room_subscriptions.into_keys().collect();
    let expected: BTreeSet<_> = (0..MAX_OPENED_ROOMS).map(room).collect();
    assert_eq!(subscribed, expected);
    Ok(())
}

#[test]
fn opening_a_room_again_makes_it_the_last_to_go() -> TestResult {
    let mut connection = rooms_connection(None);
    for n in 0..MAX_OPENED_ROOMS {
        connection.open_room(&room(n));
    }
    connection.open_room(&room(0));
    connection.open_room(&room(MAX_OPENED_ROOMS));

    let outgoing = connection.next_request(RequestInput::default())?;

    let subscribed = outgoing.request.room_subscriptions;
    assert!(subscribed.contains_key(&room(0)));
    assert!(!subscribed.contains_key(&room(1)));
    Ok(())
}

#[test]
fn opening_rooms_never_drops_a_pinned_room() -> TestResult {
    let mut connection = rooms_connection(None);
    let pinned = some_room().to_owned();
    connection.set_pinned_rooms(BTreeSet::from([pinned.clone()]));
    for n in 0..=MAX_OPENED_ROOMS {
        connection.open_room(&room(n));
    }

    let outgoing = connection.next_request(RequestInput::default())?;

    let subscribed: BTreeSet<_> = outgoing.request.room_subscriptions.into_keys().collect();
    let expected: BTreeSet<_> = (1..=MAX_OPENED_ROOMS).map(room).chain([pinned]).collect();
    assert_eq!(subscribed, expected);
    Ok(())
}

#[test]
fn an_unchanged_set_of_rooms_interrupts_nothing() -> TestResult {
    let mut connection = rooms_connection(None);
    turn(&mut connection, answer("1", 3))?;
    connection.open_room(&room(1));
    connection.open_room(&room(2));
    let outgoing = connection.next_request(RequestInput::default())?;

    let reopened = connection.open_room(&room(1));
    assert_eq!(reopened, Default::default());

    let pinned_too = connection.set_pinned_rooms(BTreeSet::from([room(2)]));
    assert_eq!(pinned_too, Default::default());
    let unpinned = connection.set_pinned_rooms(BTreeSet::new());
    assert_eq!(unpinned, Default::default());

    let changed = connection.set_pinned_rooms(BTreeSet::from([room(3)]));
    assert_eq!(changed.added, [room(3)]);
    assert_eq!(changed.interrupt, Some(outgoing.token));
    Ok(())
}

#[test]
fn a_subscription_change_interrupts_the_request_it_would_wait_for() -> TestResult {
    let mut connection = rooms_connection(None);
    turn(&mut connection, answer("1", 3))?;
    turn(&mut connection, answer("2", 3))?;
    let long_poll = connection.next_request(RequestInput::default())?;

    let change = connection.open_room(some_room());

    assert_eq!(change.added, [some_room().to_owned()]);
    assert_eq!(change.interrupt, Some(long_poll.token));
    connection.cancel(long_poll.token)?;
    let next = connection.next_request(RequestInput::default())?;
    assert!(next.request.room_subscriptions.contains_key(some_room()));
    assert_eq!(next.request.pos, long_poll.request.pos);
    assert_eq!(common::list_range(&next), common::list_range(&long_poll));
    Ok(())
}

#[test]
fn the_small_window_is_not_interrupted() -> TestResult {
    let mut connection = rooms_connection(None);
    connection.next_request(RequestInput::default())?;

    assert_eq!(connection.open_room(some_room()).interrupt, None);
    Ok(())
}

#[test]
fn nothing_to_interrupt_while_a_batch_is_being_stored() -> TestResult {
    let mut connection = rooms_connection(None);
    turn(&mut connection, answer("1", 3))?;
    let outgoing = connection.next_request(RequestInput::default())?;
    let batch = connection.on_response(outgoing.token, answer("2", 3))?;

    assert_eq!(connection.open_room(some_room()).interrupt, None);

    connection.commit(batch.id())?;
    let next = connection.next_request(RequestInput::default())?;
    assert!(next.request.room_subscriptions.contains_key(some_room()));
    Ok(())
}

#[test]
fn subscriptions_outlive_a_reset() -> TestResult {
    let mut connection = rooms_connection(Some("pos"));
    connection.open_room(some_room());
    let failed = connection.next_request(RequestInput::default())?;
    connection.on_failure(failed.token, SyncFailure::UnknownPos)?;

    let restarted = connection.next_request(RequestInput::default())?;

    assert!(
        restarted
            .request
            .room_subscriptions
            .contains_key(some_room())
    );
    Ok(())
}

#[test]
fn the_e2ee_connection_has_no_subscriptions() -> TestResult {
    let mut connection = e2ee_connection(None);
    assert_eq!(connection.open_room(some_room()), Default::default());

    let outgoing = connection.next_request(RequestInput::default())?;

    assert!(outgoing.request.room_subscriptions.is_empty());
    assert!(outgoing.request.lists.is_empty());
    Ok(())
}

#[test]
fn a_batch_gathers_a_room_from_all_over_the_response() -> TestResult {
    let (room_only, extensions_only) = (room(1), room(2));
    let mut response = answer("1", 2);
    response
        .rooms
        .insert(room_only.clone(), v5::response::Room::new());
    response.extensions.typing.rooms.insert(
        room_only.clone(),
        Raw::new(&json!({ "type": "m.typing", "content": { "user_ids": [] } }))?.cast_unchecked(),
    );
    response.extensions.receipts.rooms.insert(
        extensions_only.clone(),
        Raw::new(&json!({ "type": "m.receipt", "content": {} }))?.cast_unchecked(),
    );
    response.extensions.account_data.rooms.insert(
        extensions_only.clone(),
        vec![Raw::new(&json!({ "type": "m.tag", "content": {} }))?.cast_unchecked()],
    );
    response.extensions.account_data.global =
        vec![Raw::new(&json!({ "type": "m.direct", "content": {} }))?.cast_unchecked()];

    let (_, batch) = turn(&mut rooms_connection(None), response)?;

    let first = &batch.rooms[&room_only];
    assert!(first.room.is_some() && first.typing.is_some() && first.receipts.is_none());
    let second = &batch.rooms[&extensions_only];
    assert!(second.room.is_none() && second.receipts.is_some());
    assert_eq!(second.account_data.len(), 1);
    assert_eq!(batch.account_data.len(), 1);
    assert_eq!(batch.list_count, Some(2));
    assert!(batch.new_session);
    Ok(())
}

#[test]
fn sticky_events_from_their_extension_go_with_their_room() -> TestResult {
    let mut response = answer("1", 1);
    let sticky = json!({
        "type": "org.matrix.msc4143.rtc.member", "event_id": "$m", "sender": "@other:localhost",
        "origin_server_ts": 1, "msc4354_sticky": { "duration_ms": 3_600_000 },
        "content": { "msc4354_sticky_key": "device" },
    });
    let mut room_events = v5::response::StickyEventsRoom::default();
    room_events.events = vec![Raw::new(&sticky)?.cast_unchecked()];
    response
        .extensions
        .sticky_events
        .rooms
        .insert(room(1), room_events);

    let (outgoing, batch) = turn(&mut rooms_connection(None), response)?;

    assert_eq!(
        outgoing.request.extensions.sticky_events.enabled,
        Some(true)
    );
    let room = &batch.rooms[&room(1)];
    assert!(room.room.is_none());
    assert_eq!(room.sticky_events.len(), 1);
    Ok(())
}

#[test]
fn a_batch_carries_the_input_of_the_olm_machine() -> TestResult {
    let mut response = v5::Response::new("1".to_owned());
    let mut to_device = v5::response::ToDevice::default();
    to_device.next_batch = "token-2".to_owned();
    to_device.events =
        vec![Raw::new(&json!({ "type": "m.dummy", "content": {} }))?.cast_unchecked()];
    response.extensions.to_device = Some(to_device);
    response
        .extensions
        .e2ee
        .device_lists
        .changed
        .push(some_user().to_owned());
    response.extensions.e2ee.device_unused_fallback_key_types = Some(Vec::new());

    let (_, batch) = turn(&mut e2ee_connection(Some("0")), response)?;

    let encryption = batch.encryption;
    assert_eq!(encryption.to_device_next_batch.as_deref(), Some("token-2"));
    assert_eq!(encryption.to_device_events.len(), 1);
    assert_eq!(encryption.device_lists.changed, [some_user().to_owned()]);
    assert_eq!(encryption.unused_fallback_key_types, Some(Vec::new()));
    assert!(!batch.new_session);
    Ok(())
}

#[test]
fn a_late_call_of_a_replaced_instance_is_stale_for_its_successor() -> TestResult {
    let mut replaced = Connection::e2ee(Some("pos".to_owned()), Generation(1));
    let late = replaced.next_request(RequestInput::default())?;
    let late_batch = replaced.on_response(late.token, answer("late", 1))?;
    let late_request = {
        let mut other = Connection::e2ee(Some("pos".to_owned()), Generation(1));
        other.next_request(RequestInput::default())?.token
    };

    let mut successor = Connection::e2ee(Some("pos".to_owned()), Generation(2));
    let current = successor.next_request(RequestInput::default())?;

    assert!(matches!(
        successor.on_response(late_request, answer("late", 1)),
        Err(Stale)
    ));
    assert_eq!(
        successor.on_failure(late_request, SyncFailure::UnknownPos),
        Err(Stale)
    );
    assert_eq!(successor.cancel(late_request), Err(Stale));
    assert_eq!(successor.pos(), Some("pos"));

    let batch = successor.on_response(current.token, answer("next", 1))?;
    assert_eq!(successor.commit(late_batch.id()), Err(Stale));
    assert_eq!(successor.abandon(late_batch.id()), Err(Stale));
    assert_eq!(successor.commit(batch.id()), Ok(()));
    Ok(())
}

#[test]
fn the_two_connections_of_a_generation_do_not_take_each_others_calls() -> TestResult {
    let mut rooms = rooms_connection(None);
    let mut e2ee = e2ee_connection(None);
    let rooms_request = rooms.next_request(RequestInput::default())?;
    let e2ee_request = e2ee.next_request(RequestInput::default())?;

    assert!(matches!(
        e2ee.on_response(rooms_request.token, answer("1", 1)),
        Err(Stale)
    ));

    let rooms_batch = rooms.on_response(rooms_request.token, answer("1", 1))?;
    let e2ee_batch = e2ee.on_response(e2ee_request.token, answer("2", 1))?;
    assert_eq!(e2ee.commit(rooms_batch.id()), Err(Stale));
    assert_eq!(rooms.commit(e2ee_batch.id()), Err(Stale));
    Ok(())
}

#[test]
fn a_push_looks_at_one_room_with_its_own_connection_and_no_wait() -> TestResult {
    let mut connection = Connection::push_room(some_user(), some_room(), Generation::default());

    let outgoing = connection.next_request(RequestInput::default())?;

    assert_eq!(
        outgoing.request.conn_id.as_deref(),
        Some(PUSH_ROOM_CONNECTION)
    );
    assert_eq!(outgoing.request.timeout, Some(Duration::ZERO));
    assert_eq!(outgoing.request.pos, None);
    assert!(
        outgoing
            .request
            .room_subscriptions
            .contains_key(some_room())
    );
    assert!(
        outgoing
            .request
            .extensions
            .to_device
            .enabled
            .is_none_or(|on| !on)
    );
    Ok(())
}

#[test]
fn the_rooms_to_share_into_are_listed_to_the_end_without_ever_waiting() -> TestResult {
    let mut connection =
        Connection::share_rooms(some_user(), Some("7".to_owned()), Generation::default());
    let mut ends = Vec::new();
    let mut pos = 7;
    while !connection.has_whole_list() {
        let outgoing = connection.next_request(RequestInput::default())?;
        let request = &outgoing.request;
        assert_eq!(request.conn_id.as_deref(), Some(SHARE_ROOMS_CONNECTION));
        assert_eq!(request.pos, Some(pos.to_string()));
        assert_eq!(request.timeout, Some(Duration::ZERO));
        let extensions = &request.extensions;
        assert_eq!(extensions.account_data.enabled, Some(true));
        assert_eq!(extensions.to_device.enabled, None);
        assert_eq!(extensions.e2ee.enabled, None);
        assert_eq!(extensions.receipts.enabled, None);
        assert_eq!(extensions.typing.enabled, None);
        ends.extend(
            request.lists[ALL_ROOMS_LIST]
                .ranges
                .iter()
                .map(|range| range.1),
        );
        pos += 1;
        let batch = connection.on_response(outgoing.token, answer(&pos.to_string(), 250))?;
        connection.commit(batch.id())?;
    }

    let ends: Vec<u64> = ends.into_iter().map(u64::from).collect();
    assert_eq!(ends, [19, 99, 199, 249]);
    Ok(())
}

#[test]
fn a_ring_watch_looks_at_once_and_then_waits_for_news_of_the_room() -> TestResult {
    let mut connection = Connection::ring_watch(some_user(), some_room(), 2, Generation::default());

    let first = connection.next_request(RequestInput::default())?;
    let batch = connection.on_response(first.token, answer("1", 1))?;
    connection.commit(batch.id())?;
    let second = connection.next_request(RequestInput::default())?;

    assert_eq!(
        first.request.conn_id,
        Some(format!("{RING_WATCH_CONNECTION}-2"))
    );
    assert_eq!(first.request.timeout, Some(Duration::ZERO));
    assert_eq!(first.request.pos, None);
    assert_eq!(second.request.timeout, Some(POLL_TIMEOUT));
    assert_eq!(second.request.pos.as_deref(), Some("1"));
    assert!(second.request.room_subscriptions.contains_key(some_room()));
    assert!(second.request.lists.is_empty());
    Ok(())
}

#[test]
fn the_keys_of_a_push_keep_to_the_token_of_the_crypto_store() -> TestResult {
    let mut connection = Connection::push_keys(Generation::default());

    let outgoing = connection.next_request(e2ee_input("token"))?;

    assert_eq!(
        outgoing.request.conn_id.as_deref(),
        Some(PUSH_KEYS_CONNECTION)
    );
    assert_eq!(outgoing.request.timeout, Some(Duration::ZERO));
    assert_eq!(
        outgoing.request.extensions.to_device.since.as_deref(),
        Some("token")
    );
    assert!(
        outgoing
            .request
            .extensions
            .to_device
            .enabled
            .is_some_and(|on| on)
    );
    Ok(())
}
