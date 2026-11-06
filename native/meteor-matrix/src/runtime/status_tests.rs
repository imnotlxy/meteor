use super::{Link, SyncHealth};
use meteor_dto::{ErrorCode, SyncState};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

fn at(seconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(seconds)
}

fn network_down() -> (ErrorCode, String) {
    (ErrorCode::Network, "no route".to_owned())
}

fn running() -> SyncHealth {
    let mut health = SyncHealth::default();
    health.on_progress(Link::Rooms, true);
    health
}

#[test]
fn the_room_list_has_to_run_for_sync_to_be_idle() {
    let mut health = SyncHealth::default();
    let priming = health.on_progress(Link::Rooms, false);
    assert_eq!(priming.status.state, SyncState::Updating);
    assert!(!priming.caught_up);

    let e2ee = health.on_progress(Link::E2ee, false);
    assert_eq!(e2ee.status.state, SyncState::Updating);

    let running = health.on_progress(Link::Rooms, true);
    assert_eq!(running.status.state, SyncState::Idle);
    assert!(running.caught_up);
    assert!(!running.recovered);
}

#[test]
fn e2ee_rounds_leave_the_room_list_running() {
    let mut health = running();
    let round = health.on_progress(Link::E2ee, false);
    assert_eq!(round.status.state, SyncState::Idle);
    assert!(!round.caught_up);
}

#[test]
fn offline_is_connecting_with_no_time_to_count_down_to() {
    let mut health = running();
    let status = health.on_offline(Link::Rooms, false).status;
    assert_eq!(status.state, SyncState::Connecting);
    assert_eq!(status.retry_at_millis, None);
    assert!(!status.persistent);
}

#[test]
fn a_wait_shows_when_both_connections_are_back() {
    let mut health = running();
    let first = health.on_waiting(Link::Rooms, at(30), false).status;
    assert_eq!(first.state, SyncState::Connecting);
    assert_eq!(first.retry_at_millis, Some(30_000));

    let second = health.on_waiting(Link::E2ee, at(20), false).status;
    assert_eq!(second.retry_at_millis, Some(30_000));
}

#[test]
fn a_connection_waiting_for_the_server_outweighs_one_waiting_for_the_clock() {
    let mut health = running();
    health.on_waiting(Link::Rooms, at(30), false);
    let status = health.on_offline(Link::E2ee, false).status;
    assert_eq!(status.retry_at_millis, None);
}

#[test]
fn sync_failing_against_a_server_that_answers_says_so_in_the_words_of_main() {
    let mut health = running();
    let status = health.on_waiting(Link::Rooms, at(5), true).status;
    assert_eq!(status.state, SyncState::Connecting);
    assert_eq!(status.error_code, Some(ErrorCode::SyncKeepsFailing));
    assert_eq!(
        status.error_details.as_deref(),
        Some("The homeserver is reachable, but its sync requests keep failing.")
    );
}

#[test]
fn trying_again_does_not_flicker_while_sync_keeps_failing() {
    let mut health = running();
    health.on_waiting(Link::Rooms, at(5), true);
    let status = health.on_resuming(Link::Rooms, true).status;
    assert_eq!(status.state, SyncState::Connecting);
    assert_eq!(status.error_code, Some(ErrorCode::SyncKeepsFailing));
    assert_eq!(status.retry_at_millis, None);
}

fn keeps_failing_shown(health: &mut SyncHealth, link: Link, other: Link) {
    let waiting = health.on_waiting(link, at(10), true);
    assert_eq!(waiting.status.error_code, Some(ErrorCode::SyncKeepsFailing));
    let round = health.on_progress(other, true);
    assert_eq!(
        round.status.error_code,
        Some(ErrorCode::SyncKeepsFailing),
        "{other:?} getting through took back what {link:?} says"
    );
    let resuming = health.on_resuming(link, true);
    assert_eq!(
        resuming.status.error_code,
        Some(ErrorCode::SyncKeepsFailing)
    );
    let round = health.on_progress(other, true);
    assert_eq!(round.status.error_code, Some(ErrorCode::SyncKeepsFailing));
}

#[test]
fn a_connection_getting_through_leaves_the_other_one_failing() {
    keeps_failing_shown(&mut running(), Link::Rooms, Link::E2ee);
    keeps_failing_shown(&mut running(), Link::E2ee, Link::Rooms);
}

#[test]
fn the_note_stays_until_the_last_failing_connection_gets_through() {
    let mut health = running();
    health.on_waiting(Link::Rooms, at(10), true);
    health.on_waiting(Link::E2ee, at(10), true);

    let first = health.on_progress(Link::Rooms, true);
    assert_eq!(first.status.error_code, Some(ErrorCode::SyncKeepsFailing));

    let last = health.on_progress(Link::E2ee, true);
    assert_eq!(last.status.state, SyncState::Idle);
    assert_eq!(last.status.error_code, None);
}

#[test]
fn a_connection_that_got_through_no_longer_counts_as_failing() {
    let mut health = running();
    health.on_waiting(Link::Rooms, at(10), true);
    health.on_progress(Link::Rooms, true);

    let other = health.on_waiting(Link::E2ee, at(10), false);
    assert_eq!(other.status.error_code, None);
}

#[test]
fn a_look_at_the_server_tells_why_rather_than_that_it_keeps_failing() {
    let mut health = running();
    health.on_offline(Link::Rooms, true);
    let status = health.on_probed(Some(network_down())).status;
    assert_eq!(status.error_code, Some(ErrorCode::Network));
    assert_eq!(status.error_details.as_deref(), Some("no route"));

    let answered = health.on_probed(None).status;
    assert_eq!(answered.error_code, Some(ErrorCode::SyncKeepsFailing));
}

#[test]
fn a_look_finishing_after_sync_came_back_leaves_it_alone() {
    let mut health = running();
    health.on_offline(Link::Rooms, false);
    health.on_progress(Link::Rooms, true);
    let status = health.on_probed(Some(network_down())).status;
    assert_eq!(status.state, SyncState::Idle);
    assert_eq!(status.error_code, None);
}

#[test]
fn only_coming_back_from_a_failure_counts_as_recovering() {
    let mut health = running();
    health.on_offline(Link::Rooms, false);
    let priming = health.on_progress(Link::Rooms, false);
    assert!(!priming.recovered, "the room list is not up to date yet");

    let back = health.on_progress(Link::Rooms, true);
    assert!(back.recovered);
    assert!(back.caught_up);

    let later = health.on_progress(Link::Rooms, true);
    assert!(!later.recovered);
    assert!(!later.caught_up);
}

#[test]
fn a_restart_shows_its_time_and_cause_until_the_next_round() {
    let mut health = running();
    let status = health.on_restart_due(at(7), network_down()).status;
    assert_eq!(status.state, SyncState::Connecting);
    assert_eq!(status.retry_at_millis, Some(7_000));
    assert_eq!(status.error_code, Some(ErrorCode::Network));

    let back = health.on_progress(Link::Rooms, true);
    assert_eq!(back.status.state, SyncState::Idle);
    assert!(back.recovered);
}

#[test]
fn a_server_without_sliding_sync_stays_on_screen_until_it_has_it() {
    let mut health = running();
    let status = health.on_unsupported(true).status;
    assert_eq!(status.state, SyncState::Connecting);
    assert_eq!(status.error_code, Some(ErrorCode::Unsupported));
    assert!(status.persistent);

    let status = health.on_unsupported(false).status;
    assert_eq!(status.state, SyncState::Idle);
}

#[test]
fn nothing_of_how_sync_was_doing_survives_a_stop() {
    let mut health = running();
    health.on_waiting(Link::Rooms, at(5), true);
    let stopped = health.on_stopped();
    assert_eq!(stopped.status.state, SyncState::Updating);
    assert_eq!(stopped.status.error_code, None);

    let back = health.on_progress(Link::Rooms, true);
    assert!(back.caught_up);
    assert!(!back.recovered);
}
