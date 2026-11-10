//! How the room list window moves, with the steps of the SDK's request
//! generator and `RoomListService` state machine.

mod common;

use common::{TestResult, answer, list_range, rooms_connection, turn};
use meteor_sync::{POLL_TIMEOUT, RequestInput, SyncFailure};
use std::time::Duration;

/// Runs one turn per expected step of (range end, whether it long-polls).
fn expect_steps(
    connection: &mut meteor_sync::Connection,
    count: u32,
    steps: &[(u64, bool)],
) -> TestResult {
    for (index, (end, long_polls)) in steps.iter().enumerate() {
        let (outgoing, _) = turn(connection, answer(&format!("p{index}"), count))?;
        assert_eq!(list_range(&outgoing), Some((0, *end)), "step {index}");
        let expected = if *long_polls {
            POLL_TIMEOUT
        } else {
            Duration::ZERO
        };
        assert_eq!(outgoing.request.timeout, Some(expected), "step {index}");
    }
    Ok(())
}

#[test]
fn the_window_grows_by_batches_and_long_polls_once_it_covers_the_list() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(
        &mut connection,
        250,
        &[
            (19, false),
            (99, false),
            (199, false),
            (249, false),
            (249, true),
            (249, true),
        ],
    )
}

#[test]
fn a_short_list_is_covered_by_the_first_grown_window() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 7, &[(19, false), (6, false), (6, true)])
}

#[test]
fn an_empty_list_asks_for_the_first_room_only() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 0, &[(19, false), (0, false), (0, true)])
}

#[test]
fn a_list_that_grows_past_the_window_grows_it_again() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 7, &[(19, false), (6, false)])?;
    expect_steps(&mut connection, 9, &[(6, true), (8, false), (8, true)])
}

#[test]
fn a_list_that_shrinks_shrinks_the_window() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 7, &[(19, false), (6, false)])?;
    expect_steps(&mut connection, 3, &[(6, true), (2, true)])
}

#[test]
fn an_answer_without_the_list_leaves_the_window_as_it_is() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 250, &[(19, false), (99, false)])?;

    let (outgoing, _) = turn(
        &mut connection,
        ruma::api::client::sync::sync_events::v5::Response::new("quiet".to_owned()),
    )?;

    assert_eq!(list_range(&outgoing), Some((0, 199)));
    let next = connection.next_request(RequestInput::default())?;
    assert_eq!(list_range(&next), Some((0, 199)));
    Ok(())
}

#[test]
fn a_failure_goes_back_to_the_small_window_from_the_same_position() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 250, &[(19, false), (99, false)])?;

    let failed = connection.next_request(RequestInput::default())?;
    connection.on_failure(failed.token, SyncFailure::Transport)?;
    assert!(!connection.is_running());

    let next = connection.next_request(RequestInput::default())?;
    assert_eq!(list_range(&next), Some((0, 19)));
    assert_eq!(next.request.timeout, Some(Duration::ZERO));
    assert_eq!(next.request.pos, failed.request.pos);
    Ok(())
}

#[test]
fn a_failed_first_request_stays_on_the_small_window() -> TestResult {
    let mut connection = rooms_connection(None);
    let failed = connection.next_request(RequestInput::default())?;
    connection.on_failure(failed.token, SyncFailure::Transport)?;

    expect_steps(&mut connection, 7, &[(19, false), (6, false), (6, true)])
}

#[test]
fn a_long_silence_goes_back_to_the_small_window() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 7, &[(19, false), (6, false), (6, true)])?;

    let still_fresh = connection.next_request(RequestInput {
        quiet_for: Duration::from_secs(1800),
        ..RequestInput::default()
    })?;
    assert_eq!(list_range(&still_fresh), Some((0, 6)));
    connection.cancel(still_fresh.token)?;

    let stale = connection.next_request(RequestInput {
        quiet_for: Duration::from_secs(1801),
        ..RequestInput::default()
    })?;
    assert_eq!(list_range(&stale), Some((0, 19)));
    assert_eq!(stale.request.timeout, Some(Duration::ZERO));
    Ok(())
}

#[test]
fn stopping_goes_back_to_the_small_window_from_the_same_position() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 7, &[(19, false), (6, false), (6, true)])?;
    let pos = connection.pos().map(str::to_owned);

    connection.stop();

    let next = connection.next_request(RequestInput::default())?;
    assert_eq!(list_range(&next), Some((0, 19)));
    assert_eq!(next.request.pos, pos);
    Ok(())
}

#[test]
fn the_room_list_runs_once_the_grown_window_is_answered() -> TestResult {
    let mut connection = rooms_connection(None);
    assert!(!connection.is_running());
    turn(&mut connection, answer("1", 250))?;
    assert!(!connection.is_running());
    turn(&mut connection, answer("2", 250))?;
    assert!(connection.is_running());
    Ok(())
}

#[test]
fn the_whole_list_is_in_only_once_a_window_covering_it_is_answered() -> TestResult {
    let mut connection = rooms_connection(None);
    for position in ["1", "2", "3"] {
        turn(&mut connection, answer(position, 250))?;
        assert!(!connection.has_whole_list(), "after answer {position}");
    }
    assert!(connection.is_running(), "running says less than that");

    turn(&mut connection, answer("4", 250))?;

    assert!(connection.has_whole_list());
    Ok(())
}

#[test]
fn a_list_that_grew_past_the_window_is_no_longer_whole() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 7, &[(19, false), (6, false)])?;
    assert!(connection.has_whole_list());

    turn(&mut connection, answer("more", 9))?;
    assert!(!connection.has_whole_list());

    turn(&mut connection, answer("all", 9))?;
    assert!(connection.has_whole_list());
    Ok(())
}

#[test]
fn a_failure_and_a_stop_take_the_whole_list_back() -> TestResult {
    let mut connection = rooms_connection(None);
    expect_steps(&mut connection, 7, &[(19, false), (6, false)])?;
    let failed = connection.next_request(RequestInput::default())?;
    connection.on_failure(failed.token, SyncFailure::Transport)?;
    assert!(!connection.has_whole_list());

    expect_steps(&mut connection, 7, &[(19, false), (6, false)])?;
    assert!(connection.has_whole_list());
    connection.stop();
    assert!(!connection.has_whole_list());
    Ok(())
}
