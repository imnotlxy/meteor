//! The bookkeeping of the queue, without a server: what gets asked, when an
//! earlier answer still counts and when a room is done.

use super::*;
use ruma::room_id;

const SESSION: &str = "session";

fn room() -> &'static RoomId {
    room_id!("!room:server")
}

fn keys(sessions: &[(&str, u32)]) -> RoomKeys {
    sessions
        .iter()
        .map(|(session, index)| ((*session).to_owned(), *index))
        .collect()
}

fn next_key(downloads: &KeyDownloads) -> QueuedKey {
    match downloads.queue().next_work() {
        Some(Work::Ask(key)) => key,
        _ => panic!("nothing to ask"),
    }
}

fn nothing_to_ask(downloads: &KeyDownloads) -> bool {
    !matches!(downloads.queue().next_work(), Some(Work::Ask(_)))
}

fn add(downloads: &KeyDownloads, sessions: &[(&str, u32)], request: KeyRequest) {
    downloads.queue().add(room(), keys(sessions), request);
}

fn answer(downloads: &KeyDownloads, key: QueuedKey, asked: Asked) {
    downloads.queue().answered(key, asked);
}

fn asked_and_missing(downloads: &KeyDownloads, sessions: &[(&str, u32)], request: KeyRequest) {
    add(downloads, sessions, request);
    let key = next_key(downloads);
    answer(downloads, key, Asked::Missing);
}

fn fetching(downloads: &KeyDownloads) -> bool {
    downloads.queue().rooms.contains_key(room())
}

fn failure() -> Asked {
    Asked::Failed(HubError::new(ErrorCode::Unknown, "failed"))
}

fn applied(downloads: &KeyDownloads) -> Option<RoomKeysOutcome> {
    downloads.queue().finish_applying(room())
}

#[test]
fn a_session_wanted_twice_is_asked_for_once_as_far_back_as_needed() {
    let downloads = KeyDownloads::default();

    add(&downloads, &[(SESSION, 5)], KeyRequest::History);
    add(&downloads, &[(SESSION, 2)], KeyRequest::RoomOpened);
    add(&downloads, &[(SESSION, 7)], KeyRequest::NewEvent);

    assert_eq!(next_key(&downloads).message_index, 2);
    assert!(nothing_to_ask(&downloads));
}

#[test]
fn wanting_a_session_being_asked_for_adds_no_request() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 2)], KeyRequest::RoomOpened);
    let running = next_key(&downloads);

    add(&downloads, &[(SESSION, 2)], KeyRequest::History);
    add(&downloads, &[(SESSION, 3)], KeyRequest::NewEvent);

    assert!(nothing_to_ask(&downloads));
    answer(&downloads, running, Asked::Held { fetched: true });
    assert!(nothing_to_ask(&downloads));
}

#[test]
fn an_earlier_message_than_the_one_being_asked_for_gets_its_turn() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 5)], KeyRequest::History);
    let running = next_key(&downloads);

    add(&downloads, &[(SESSION, 1)], KeyRequest::History);
    answer(&downloads, running, Asked::Held { fetched: true });

    assert_eq!(next_key(&downloads).message_index, 1);
}

#[test]
fn what_the_backup_lacks_is_not_asked_for_again_by_history() {
    let downloads = KeyDownloads::default();
    asked_and_missing(&downloads, &[(SESSION, 2)], KeyRequest::History);

    add(&downloads, &[(SESSION, 2)], KeyRequest::History);
    add(&downloads, &[(SESSION, 4)], KeyRequest::RoomOpened);

    assert!(nothing_to_ask(&downloads));
}

#[test]
fn opening_a_room_tells_of_a_lacking_key_without_asking() {
    let downloads = KeyDownloads::default();
    asked_and_missing(&downloads, &[(SESSION, 2)], KeyRequest::History);

    add(&downloads, &[(SESSION, 2)], KeyRequest::RoomOpened);

    assert!(nothing_to_ask(&downloads));
    let Some(outcome) = applied(&downloads) else {
        panic!("no outcome");
    };
    assert_eq!(outcome.status, RoomKeyDownloadStatus::KeysNotInBackup);
    assert_eq!(outcome.report, KeyReport::Always);
}

#[test]
fn a_new_event_asks_again_for_what_the_backup_lacked() {
    let downloads = KeyDownloads::default();
    asked_and_missing(&downloads, &[(SESSION, 2)], KeyRequest::History);

    add(&downloads, &[(SESSION, 3)], KeyRequest::NewEvent);

    assert_eq!(next_key(&downloads).session_id, SESSION);
}

#[test]
fn an_earlier_message_than_the_answer_covers_is_asked_for() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 5)], KeyRequest::History);
    let key = next_key(&downloads);
    answer(&downloads, key, Asked::Held { fetched: true });

    add(&downloads, &[(SESSION, 5)], KeyRequest::History);
    assert!(nothing_to_ask(&downloads));
    add(&downloads, &[(SESSION, 4)], KeyRequest::History);

    assert_eq!(next_key(&downloads).message_index, 4);
}

#[test]
fn a_failure_says_nothing_about_the_next_look() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 2)], KeyRequest::History);
    let key = next_key(&downloads);
    answer(&downloads, key, failure());

    add(&downloads, &[(SESSION, 2)], KeyRequest::History);

    assert_eq!(next_key(&downloads).session_id, SESSION);
}

#[test]
fn another_backup_forgets_all_answers() {
    let downloads = KeyDownloads::default();
    asked_and_missing(&downloads, &[(SESSION, 2)], KeyRequest::History);

    downloads.backup_opened("2".to_owned());
    assert!(matches!(downloads.queue().next_work(), Some(Work::Look(version)) if version == "2"));
    add(&downloads, &[(SESSION, 2)], KeyRequest::History);

    assert_eq!(next_key(&downloads).session_id, SESSION);
}

#[test]
fn a_finished_verification_asks_again_for_what_was_lacking_and_nothing_else() {
    let downloads = KeyDownloads::default();
    asked_and_missing(&downloads, &[("lacking", 2)], KeyRequest::History);
    add(&downloads, &[("held", 2)], KeyRequest::History);
    let held = next_key(&downloads);
    answer(&downloads, held, Asked::Held { fetched: false });

    downloads.ask_again_for_missing();

    assert_eq!(next_key(&downloads).session_id, "lacking");
    assert!(nothing_to_ask(&downloads));
}

#[test]
fn a_recovered_connection_asks_again_only_for_what_failed() {
    let downloads = KeyDownloads::default();
    asked_and_missing(&downloads, &[("lacking", 2)], KeyRequest::History);
    add(&downloads, &[("failed", 2)], KeyRequest::History);
    let failed = next_key(&downloads);
    answer(&downloads, failed, failure());

    downloads.ask_again_for_failed();

    assert_eq!(next_key(&downloads).session_id, "failed");
    assert!(nothing_to_ask(&downloads));
}

#[test]
fn a_chance_during_a_request_brings_that_request_again() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 2)], KeyRequest::History);
    let running = next_key(&downloads);

    downloads.ask_again_for_missing();
    answer(&downloads, running, Asked::Missing);

    let again = next_key(&downloads);
    assert_eq!(again.session_id, SESSION);
    answer(&downloads, again, Asked::Missing);
    assert!(nothing_to_ask(&downloads));
}

#[test]
fn a_recovered_connection_lets_an_answer_on_its_way_stand() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 2)], KeyRequest::History);
    let running = next_key(&downloads);

    downloads.ask_again_for_failed();
    answer(&downloads, running, Asked::Missing);

    assert!(nothing_to_ask(&downloads));
}

#[test]
fn a_key_found_during_a_chance_needs_no_second_request() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 2)], KeyRequest::History);
    let running = next_key(&downloads);

    downloads.ask_again_for_missing();
    answer(&downloads, running, Asked::Held { fetched: true });

    assert!(nothing_to_ask(&downloads));
}

#[test]
fn a_room_is_fetching_until_its_last_request_is_over() {
    let downloads = KeyDownloads::default();
    add(
        &downloads,
        &[("first", 0), ("second", 0)],
        KeyRequest::RoomOpened,
    );
    let first = next_key(&downloads);
    answer(&downloads, first, failure());
    assert!(fetching(&downloads));
    assert!(downloads.queue().rooms[room()].is_asking());

    let second = next_key(&downloads);
    answer(&downloads, second, Asked::Held { fetched: true });

    assert!(!downloads.queue().rooms[room()].is_asking());
    let Some(outcome) = applied(&downloads) else {
        panic!("no outcome");
    };
    assert_eq!(outcome.status, RoomKeyDownloadStatus::Failed);
    assert!(!fetching(&downloads));
}

#[test]
fn keys_wanted_while_others_are_tried_put_off_the_outcome() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("first", 0)], KeyRequest::RoomOpened);
    let first = next_key(&downloads);
    answer(&downloads, first, Asked::Missing);
    add(&downloads, &[("second", 0)], KeyRequest::History);

    assert!(applied(&downloads).is_none());
    let second = next_key(&downloads);
    answer(&downloads, second, Asked::Held { fetched: true });

    let Some(outcome) = applied(&downloads) else {
        panic!("no outcome");
    };
    assert_eq!(outcome.status, RoomKeyDownloadStatus::KeysNotInBackup);
}

#[test]
fn a_room_only_looked_at_in_the_background_ends_without_a_word() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 0)], KeyRequest::NewEvent);
    let key = next_key(&downloads);

    answer(&downloads, key, Asked::Missing);

    assert!(!fetching(&downloads));
}

#[test]
fn without_a_backup_the_rest_of_the_room_is_not_asked_for() {
    let downloads = KeyDownloads::default();
    add(
        &downloads,
        &[("first", 0), ("second", 0)],
        KeyRequest::RoomOpened,
    );
    let first = next_key(&downloads);

    answer(&downloads, first, Asked::NoBackup);

    assert!(nothing_to_ask(&downloads));
    let Some(outcome) = applied(&downloads) else {
        panic!("no outcome");
    };
    assert_eq!(outcome.status, RoomKeyDownloadStatus::BackupUnavailable);
}

#[test]
fn someone_looking_at_a_room_goes_before_the_background() {
    let downloads = KeyDownloads::default();
    let elsewhere = room_id!("!elsewhere:server");
    downloads
        .queue()
        .add(elsewhere, keys(&[("background", 0)]), KeyRequest::Chance);

    add(&downloads, &[("shown", 0)], KeyRequest::RoomOpened);

    assert_eq!(next_key(&downloads).session_id, "shown");
}

#[test]
fn what_the_index_came_across_waits_for_someone_looking_at_a_room() {
    let downloads = KeyDownloads::default();
    let elsewhere = room_id!("!elsewhere:server");
    add(&downloads, &[("shown", 0)], KeyRequest::History);

    downloads
        .queue()
        .add(elsewhere, keys(&[("history", 0)]), KeyRequest::Backfill);

    assert_eq!(next_key(&downloads).session_id, "shown");
}

#[test]
fn a_look_through_a_backup_ends_once_nothing_failed() {
    let downloads = KeyDownloads::default();
    downloads.queue().looking_through = Some("1".to_owned());
    add(&downloads, &[(SESSION, 0)], KeyRequest::Chance);
    let key = next_key(&downloads);
    answer(&downloads, key, failure());
    assert!(downloads.queue().next_work().is_none());

    downloads.ask_again_for_failed();
    let key = next_key(&downloads);
    answer(&downloads, key, Asked::Missing);

    assert!(matches!(downloads.queue().next_work(), Some(Work::Looked(version)) if version == "1"));
}

#[test]
fn a_message_too_damaged_to_tell_its_index_is_wanted_from_the_session_start() {
    let event = serde_json::json!({
        "type": "m.room.encrypted",
        "event_id": "$damaged",
        "sender": "@bob:server",
        "origin_server_ts": 1,
        "content": {
            "algorithm": "m.megolm.v1.aes-sha2",
            "ciphertext": "AwgAEhAAAAAA",
            "device_id": "BOB",
            "sender_key": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "session_id": SESSION,
        },
    });
    let event = Raw::new(&event).map(Raw::cast_unchecked);

    let wanted = event.ok().and_then(|event| wanted_key_of(room(), &event));

    assert_eq!(wanted, Some(((room().to_owned(), SESSION.to_owned()), 0)));
}

fn is_fetching(downloads: &KeyDownloads) -> bool {
    let queue = downloads.queue();
    queue.rooms.get(room()).is_some_and(RoomFetch::is_awaited)
}

#[test]
fn what_only_the_index_wants_does_not_count_as_fetching() {
    let downloads = KeyDownloads::default();

    add(&downloads, &[(SESSION, 0)], KeyRequest::Backfill);
    assert!(!is_fetching(&downloads));

    let key = next_key(&downloads);
    assert!(!is_fetching(&downloads));

    answer(&downloads, key, Asked::Held { fetched: true });
    assert!(!is_fetching(&downloads));
}

#[test]
fn a_session_of_the_index_counts_once_someone_else_wants_it() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 0)], KeyRequest::Backfill);
    let running = next_key(&downloads);

    add(&downloads, &[(SESSION, 0)], KeyRequest::History);

    assert!(is_fetching(&downloads));
    assert!(nothing_to_ask(&downloads));
    answer(&downloads, running, Asked::Held { fetched: true });
    assert!(is_fetching(&downloads));
    let _ = applied(&downloads);
    assert!(!is_fetching(&downloads));
}

#[test]
fn a_session_of_the_index_waiting_its_turn_counts_once_someone_else_wants_it() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 0)], KeyRequest::Backfill);

    add(&downloads, &[(SESSION, 0)], KeyRequest::History);

    assert!(is_fetching(&downloads));
}

#[test]
fn a_key_of_the_index_being_tried_counts_once_someone_else_wants_it() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[(SESSION, 0)], KeyRequest::Backfill);
    let running = next_key(&downloads);
    answer(&downloads, running, Asked::Held { fetched: true });

    add(&downloads, &[(SESSION, 0)], KeyRequest::History);

    assert!(is_fetching(&downloads));
    let _ = applied(&downloads);
    assert!(!is_fetching(&downloads));
}

#[test]
fn someone_waiting_in_a_room_goes_before_the_index_there() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a-history", 0)], KeyRequest::Backfill);

    add(&downloads, &[("shown", 0)], KeyRequest::History);

    assert_eq!(next_key(&downloads).session_id, "shown");
}

#[test]
fn someone_waiting_does_not_wait_for_what_is_left_of_the_index() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a-history", 0)], KeyRequest::Backfill);
    add(&downloads, &[("shown", 0)], KeyRequest::RoomOpened);
    let shown = next_key(&downloads);

    answer(&downloads, shown, Asked::Held { fetched: true });

    let Some(outcome) = applied(&downloads) else {
        panic!("no outcome");
    };
    assert_eq!(outcome.report, KeyReport::Always);
    assert!(!is_fetching(&downloads));
    assert_eq!(next_key(&downloads).session_id, "a-history");
}

#[test]
fn what_the_backup_lacks_for_the_index_stays_out_of_the_outcome() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a-history", 0)], KeyRequest::Backfill);
    let history = next_key(&downloads);
    add(&downloads, &[("shown", 0)], KeyRequest::RoomOpened);
    answer(&downloads, history, Asked::Missing);
    let shown = next_key(&downloads);

    answer(&downloads, shown, Asked::Held { fetched: true });

    let Some(outcome) = applied(&downloads) else {
        panic!("no outcome");
    };
    assert_eq!(outcome.status, RoomKeyDownloadStatus::Complete);
}

#[test]
fn a_failure_for_the_index_stays_out_of_the_outcome() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a-history", 0)], KeyRequest::Backfill);
    let history = next_key(&downloads);
    add(&downloads, &[("shown", 0)], KeyRequest::RoomOpened);
    answer(&downloads, history, failure());
    let shown = next_key(&downloads);

    answer(&downloads, shown, Asked::Held { fetched: true });

    let Some(outcome) = applied(&downloads) else {
        panic!("no outcome");
    };
    assert_eq!(outcome.status, RoomKeyDownloadStatus::Complete);
}

#[test]
fn an_answer_the_index_finds_standing_stays_out_of_the_outcome() {
    let downloads = KeyDownloads::default();
    asked_and_missing(&downloads, &[(SESSION, 0)], KeyRequest::History);
    add(&downloads, &[("shown", 0)], KeyRequest::RoomOpened);
    let shown = next_key(&downloads);

    add(&downloads, &[(SESSION, 0)], KeyRequest::Backfill);
    answer(&downloads, shown, Asked::Held { fetched: true });

    let Some(outcome) = applied(&downloads) else {
        panic!("no outcome");
    };
    assert_eq!(outcome.status, RoomKeyDownloadStatus::Complete);
}
