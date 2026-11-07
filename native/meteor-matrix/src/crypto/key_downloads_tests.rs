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

fn next_fill(downloads: &KeyDownloads) -> RoomKeys {
    match downloads.queue().next_fill() {
        Some((_, asked)) => asked,
        None => panic!("no room to fill in"),
    }
}

fn brought(downloads: &KeyDownloads, sessions: &[&str]) {
    let sessions = sessions.iter().map(ToString::to_string).collect();
    downloads.changing(|queue| queue.fill_brought(&sessions));
}

fn fill_ended(downloads: &KeyDownloads, end: FillEnd) {
    downloads.changing(|queue| queue.fill_ended(end));
}

fn no_fill_due(downloads: &KeyDownloads) -> bool {
    downloads.queue().next_fill().is_none()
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
    add(&downloads, &[("first", 0)], KeyRequest::RoomOpened);
    let first = next_key(&downloads);
    add(&downloads, &[("second", 0)], KeyRequest::RoomOpened);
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
    add(&downloads, &[("first", 0)], KeyRequest::RoomOpened);
    let first = next_key(&downloads);
    add(&downloads, &[("second", 0)], KeyRequest::RoomOpened);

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
    next_fill(&downloads);
    downloads.changing(Queue::fill_dropped);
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

#[test]
fn several_keys_of_a_room_are_filled_in_while_they_are_asked_for() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::History);

    assert_eq!(next_fill(&downloads), keys(&[("a", 0), ("b", 0)]));
    assert_eq!(next_key(&downloads).session_id, "a");
    assert_eq!(next_key(&downloads).session_id, "b");
}

#[test]
fn a_single_key_is_not_worth_filling_in_the_room() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0)], KeyRequest::History);

    assert!(no_fill_due(&downloads));
}

#[test]
fn a_slow_room_leaves_the_visible_keys_of_other_rooms_alone() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Chance);
    next_fill(&downloads);
    let elsewhere = room_id!("!elsewhere:localhost");
    downloads
        .queue()
        .add(elsewhere, keys(&[("c", 0)]), KeyRequest::RoomOpened);

    let next = next_key(&downloads);

    assert_eq!(
        (next.room_id.as_ref(), next.session_id.as_str()),
        (elsewhere, "c")
    );
}

#[test]
fn a_key_a_batch_brought_needs_no_asking() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::History);
    next_fill(&downloads);

    brought(&downloads, &["a"]);

    assert_eq!(next_key(&downloads).session_id, "b");
    assert!(nothing_to_ask(&downloads));
}

#[test]
fn every_batch_goes_on_to_decrypting_before_the_room_is_through() {
    let downloads = KeyDownloads::default();
    let taken = downloads
        .fetched_receiver
        .lock()
        .map(|mut taken| taken.take());
    let Ok(Some(mut fetched)) = taken else {
        unreachable!();
    };
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::History);
    next_fill(&downloads);

    brought(&downloads, &["a", "b"]);

    let session_ids = fetched.try_recv().map(|fetched| fetched.session_ids);
    assert_eq!(
        session_ids.ok(),
        Some(["a".to_owned(), "b".to_owned()].into())
    );
}

#[test]
fn a_batch_leaves_a_key_being_asked_for_to_its_answer() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::History);
    next_fill(&downloads);
    let asked = next_key(&downloads);

    brought(&downloads, &["a"]);

    assert!(downloads.queue().rooms[room()].is_running("a"));
    answer(&downloads, asked, Asked::Held { fetched: true });
}

#[test]
fn what_a_complete_fill_did_not_bring_is_missing() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Backfill);
    next_fill(&downloads);
    assert!(nothing_to_ask(&downloads));

    brought(&downloads, &["a"]);
    fill_ended(&downloads, FillEnd::Complete);

    assert!(nothing_to_ask(&downloads));
    add(&downloads, &[("b", 0)], KeyRequest::History);
    assert!(nothing_to_ask(&downloads));
}

#[test]
fn the_index_waits_for_the_fill_of_its_room() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Backfill);

    assert!(nothing_to_ask(&downloads));
    next_fill(&downloads);
    assert!(nothing_to_ask(&downloads));
}

#[test]
fn a_room_is_filled_in_once_per_chance() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::History);
    next_fill(&downloads);
    fill_ended(&downloads, FillEnd::Complete);

    add(&downloads, &[("c", 0), ("d", 0)], KeyRequest::History);

    assert!(no_fill_due(&downloads));
    assert_eq!(next_key(&downloads).session_id, "c");
}

#[test]
fn a_new_chance_fills_in_the_room_again() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::History);
    next_fill(&downloads);
    fill_ended(&downloads, FillEnd::Complete);

    downloads.ask_again_for_missing();

    assert_eq!(next_fill(&downloads), keys(&[("a", 0), ("b", 0)]));
}

#[test]
fn a_fill_that_did_not_get_through_leaves_its_keys_to_be_asked_for_one_by_one() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Backfill);
    next_fill(&downloads);

    fill_ended(&downloads, FillEnd::NotThrough);

    assert!(no_fill_due(&downloads));
    assert_eq!(next_key(&downloads).session_id, "a");
    assert_eq!(next_key(&downloads).session_id, "b");
}

#[test]
fn a_fill_from_before_a_new_chance_says_nothing_about_what_it_lacked() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Backfill);
    next_fill(&downloads);

    downloads.ask_again_for_missing();
    fill_ended(&downloads, FillEnd::Complete);

    assert_eq!(next_fill(&downloads), keys(&[("a", 0), ("b", 0)]));
}

#[test]
fn a_key_wanted_further_back_during_a_fill_is_asked_for_after_it() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 5), ("b", 0)], KeyRequest::Backfill);
    next_fill(&downloads);
    brought(&downloads, &["a", "b"]);

    add(&downloads, &[("a", 2)], KeyRequest::History);
    fill_ended(&downloads, FillEnd::Complete);

    assert_eq!(next_key(&downloads).message_index, 2);
}

#[test]
fn without_a_backup_a_fill_ends_what_was_queued_behind_it() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::RoomOpened);
    next_fill(&downloads);

    fill_ended(&downloads, FillEnd::NoBackup);

    assert!(nothing_to_ask(&downloads));
    assert_eq!(
        applied(&downloads).map(|outcome| outcome.status),
        Some(RoomKeyDownloadStatus::BackupUnavailable)
    );
}

#[test]
fn a_failed_fill_sends_nothing_again_until_things_changed() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Backfill);
    next_fill(&downloads);

    let error = HubError::new(ErrorCode::Unknown, "boom".to_owned());
    fill_ended(&downloads, FillEnd::Failed(error));

    assert!(nothing_to_ask(&downloads));
    downloads.ask_again_for_failed();
    assert_eq!(next_key(&downloads).session_id, "a");
}

#[test]
fn a_look_through_a_backup_waits_for_the_fills() {
    let downloads = KeyDownloads::default();
    downloads.queue().looking_through = Some("1".to_owned());
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Backfill);
    next_fill(&downloads);

    assert!(downloads.queue().next_work().is_none());
    fill_ended(&downloads, FillEnd::Complete);

    assert!(matches!(
        downloads.queue().next_work(),
        Some(Work::Looked(_))
    ));
}

#[test]
fn what_is_on_screen_goes_before_the_look_through_the_backup_of_that_room() {
    let downloads = KeyDownloads::default();
    add(
        &downloads,
        &[("a", 0), ("b", 0), ("c", 0)],
        KeyRequest::Chance,
    );

    add(&downloads, &[("z", 0)], KeyRequest::History);

    assert_eq!(next_key(&downloads).session_id, "z");
}

#[test]
fn a_new_event_goes_before_the_look_through_the_backup_of_another_room() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Chance);
    let elsewhere = room_id!("!elsewhere:localhost");

    downloads
        .queue()
        .add(elsewhere, keys(&[("c", 0)]), KeyRequest::NewEvent);

    assert_eq!(next_key(&downloads).session_id, "c");
}

#[test]
fn a_session_is_not_asked_for_further_back_while_it_is_under_way() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 5)], KeyRequest::NewEvent);
    let asked = next_key(&downloads);

    add(&downloads, &[("a", 0)], KeyRequest::History);

    assert!(downloads.queue().next_pressing().is_none());
    assert!(nothing_to_ask(&downloads));
    answer(&downloads, asked, Asked::Missing);
    assert_eq!(next_key(&downloads).message_index, 0);
}

#[test]
fn helping_out_is_only_about_what_is_on_screen() {
    let downloads = KeyDownloads::default();
    downloads.queue().look_due = Some("1".to_owned());
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Chance);
    assert!(downloads.queue().next_pressing().is_none());

    add(&downloads, &[("c", 0), ("d", 0)], KeyRequest::History);

    let session_of = |work| match work {
        Some(Work::Ask(key)) => key.session_id,
        _ => panic!("nothing to ask"),
    };
    assert_eq!(session_of(downloads.queue().next_pressing()), "c");
    assert_eq!(session_of(downloads.queue().next_pressing()), "d");
    assert!(downloads.queue().next_pressing().is_none());
}

#[test]
fn a_look_through_a_backup_waits_for_requests_under_way() {
    let downloads = KeyDownloads::default();
    downloads.queue().looking_through = Some("1".to_owned());
    add(&downloads, &[("a", 0)], KeyRequest::Chance);
    let asked = next_key(&downloads);

    assert!(downloads.queue().next_work().is_none());
    answer(&downloads, asked, Asked::Missing);

    assert!(matches!(
        downloads.queue().next_work(),
        Some(Work::Looked(_))
    ));
}

#[test]
fn a_new_event_during_a_request_outdates_a_missing_answer() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0)], KeyRequest::History);
    let asked = next_key(&downloads);

    add(&downloads, &[("a", 0)], KeyRequest::NewEvent);
    answer(&downloads, asked, Asked::Missing);

    assert_eq!(next_key(&downloads).session_id, "a");
}

#[test]
fn a_new_event_during_a_request_outdates_a_failure() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0)], KeyRequest::History);
    let asked = next_key(&downloads);

    add(&downloads, &[("a", 0)], KeyRequest::NewEvent);
    answer(&downloads, asked, failure());

    assert_eq!(next_key(&downloads).session_id, "a");
}

#[test]
fn a_key_that_came_needs_no_second_request_for_a_new_event() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0)], KeyRequest::History);
    let asked = next_key(&downloads);

    add(&downloads, &[("a", 0)], KeyRequest::NewEvent);
    answer(&downloads, asked, Asked::Held { fetched: true });

    assert!(nothing_to_ask(&downloads));
}

#[test]
fn the_second_answer_after_a_new_event_stands() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0)], KeyRequest::History);
    let asked = next_key(&downloads);
    add(&downloads, &[("a", 0)], KeyRequest::NewEvent);
    answer(&downloads, asked, Asked::Missing);

    let asked = next_key(&downloads);
    answer(&downloads, asked, Asked::Missing);

    assert!(nothing_to_ask(&downloads));
}

#[test]
fn looking_at_a_room_during_a_request_outdates_nothing() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0)], KeyRequest::History);
    let asked = next_key(&downloads);

    add(&downloads, &[("a", 0)], KeyRequest::RoomOpened);
    answer(&downloads, asked, Asked::Missing);

    assert!(nothing_to_ask(&downloads));
}

#[test]
fn a_new_event_during_a_fill_keeps_its_key_out_of_what_the_fill_lacked() {
    let downloads = KeyDownloads::default();
    add(&downloads, &[("a", 0), ("b", 0)], KeyRequest::Backfill);
    next_fill(&downloads);

    add(&downloads, &[("a", 0)], KeyRequest::NewEvent);
    fill_ended(&downloads, FillEnd::Complete);

    assert_eq!(next_key(&downloads).session_id, "a");
    assert!(nothing_to_ask(&downloads));
}
