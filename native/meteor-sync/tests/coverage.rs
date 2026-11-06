//! What a batch can be trusted to say about the state of each room.

mod common;

use common::{TestResult, answer, room, rooms_connection, some_user, turn};
use meteor_sync::{Connection, RequestInput, RoomBatch, StateCoverage, StateScope, SyncBatch};
use ruma::{OwnedRoomId, api::client::sync::sync_events::v5, events::StateEventType, serde::Raw};
use serde_json::json;

fn entry(initial: Option<bool>) -> v5::response::Room {
    let mut room = v5::response::Room::new();
    room.initial = initial;
    room
}

fn answer_with(pos: &str, rooms: Vec<(OwnedRoomId, v5::response::Room)>) -> v5::Response {
    let mut response = answer(pos, 10);
    response.rooms = rooms.into_iter().collect();
    response
}

fn room_of<'a>(batch: &'a SyncBatch, room_id: &OwnedRoomId) -> &'a RoomBatch {
    match batch.rooms.get(room_id) {
        Some(room) => room,
        None => panic!("{room_id} is not in the batch"),
    }
}

fn coverage_of<'a>(batch: &'a SyncBatch, room_id: &OwnedRoomId) -> &'a StateCoverage {
    match &room_of(batch, room_id).state {
        Some(coverage) => coverage,
        None => panic!("{room_id} has no coverage"),
    }
}

fn pinned_is_covered(coverage: &StateCoverage) -> bool {
    coverage
        .selectors
        .covers(&StateEventType::RoomPinnedEvents, "")
}

fn encryption_is_gone(coverage: &StateCoverage) -> bool {
    coverage.missing_means_absent(&StateEventType::RoomEncryption, "")
}

/// Takes the connection to where the next answer is not the first.
fn going(connection: &mut Connection) -> TestResult {
    turn(connection, answer("start", 10))?;
    Ok(())
}

#[test]
fn a_batch_of_subscribed_and_other_rooms_tells_them_apart() -> TestResult {
    let (subscribed, listed) = (room(1), room(2));
    let mut connection = rooms_connection(None);
    connection.open_room(&subscribed);

    let (_, batch) = turn(
        &mut connection,
        answer_with(
            "1",
            vec![
                (subscribed.clone(), entry(Some(true))),
                (listed.clone(), entry(Some(true))),
            ],
        ),
    )?;

    let subscribed = coverage_of(&batch, &subscribed);
    assert!(pinned_is_covered(subscribed));
    assert!(subscribed.missing_means_absent(&StateEventType::RoomPinnedEvents, ""));

    let listed = coverage_of(&batch, &listed);
    assert!(!pinned_is_covered(listed));
    assert!(!listed.missing_means_absent(&StateEventType::RoomPinnedEvents, ""));
    assert!(encryption_is_gone(listed));
    Ok(())
}

#[test]
fn a_room_is_read_against_what_its_request_asked_not_what_is_subscribed_now() -> TestResult {
    let (kept, opened_late) = (room(1), room(2));
    let mut connection = rooms_connection(None);
    connection.open_room(&kept);
    let outgoing = connection.next_request(RequestInput::default())?;

    connection.open_room(&opened_late);
    let batch = connection.on_response(
        outgoing.token,
        answer_with(
            "1",
            vec![
                (kept.clone(), entry(Some(true))),
                (opened_late.clone(), entry(Some(true))),
            ],
        ),
    );

    let batch = batch.map_err(|_| "the small window is not interrupted")?;
    assert!(pinned_is_covered(coverage_of(&batch, &kept)));
    assert!(!pinned_is_covered(coverage_of(&batch, &opened_late)));
    Ok(())
}

#[test]
fn state_left_out_of_an_update_has_not_changed() -> TestResult {
    let subscribed = room(1);
    let mut connection = rooms_connection(None);
    connection.open_room(&subscribed);
    going(&mut connection)?;

    for initial in [Some(false), None] {
        let (_, batch) = turn(
            &mut connection,
            answer_with("next", vec![(subscribed.clone(), entry(initial))]),
        )?;

        let coverage = coverage_of(&batch, &subscribed);
        assert_eq!(coverage.scope, StateScope::Changes);
        assert!(pinned_is_covered(coverage), "it was asked for");
        assert!(!encryption_is_gone(coverage));
        assert!(!coverage.missing_means_absent(&StateEventType::RoomPinnedEvents, ""));
    }
    Ok(())
}

#[test]
fn a_room_first_sent_when_the_window_grew_comes_whole_in_an_ongoing_session() -> TestResult {
    let (known, new_in_window) = (room(1), room(150));
    let mut connection = rooms_connection(None);
    turn(&mut connection, answer("1", 300))?;

    let (outgoing, batch) = turn(
        &mut connection,
        answer_with(
            "2",
            vec![
                (known.clone(), entry(Some(false))),
                (new_in_window.clone(), entry(Some(true))),
            ],
        ),
    )?;

    assert!(!outgoing.starts_new_session());
    assert!(!batch.new_session);
    assert!(encryption_is_gone(coverage_of(&batch, &new_in_window)));
    assert!(!encryption_is_gone(coverage_of(&batch, &known)));
    Ok(())
}

#[test]
fn a_room_only_the_extensions_mention_claims_nothing_about_its_state() -> TestResult {
    let mentioned = room(1);
    let mut connection = rooms_connection(None);
    connection.open_room(&mentioned);
    let mut response = answer("1", 10);
    response.extensions.typing.rooms.insert(
        mentioned.clone(),
        Raw::new(&json!({ "content": { "user_ids": [] } }))?.cast_unchecked(),
    );

    let (_, batch) = turn(&mut connection, response)?;

    let room = room_of(&batch, &mentioned);
    assert!(room.typing.is_some());
    assert_eq!(room.state, None);
    Ok(())
}

#[test]
fn an_invite_claims_nothing_about_state_it_does_not_carry() -> TestResult {
    let invited = room(1);
    let mut connection = rooms_connection(None);
    let mut invite = entry(Some(true));
    invite.invite_state = Some(Vec::new());

    let (_, batch) = turn(
        &mut connection,
        answer_with("1", vec![(invited.clone(), invite)]),
    )?;

    assert_eq!(room_of(&batch, &invited).state, None);
    Ok(())
}

#[test]
fn the_e2ee_connection_claims_nothing_about_rooms() -> TestResult {
    let mentioned = room(1);
    let mut connection = common::e2ee_connection(None);

    let (_, batch) = turn(
        &mut connection,
        answer_with("1", vec![(mentioned.clone(), entry(Some(true)))]),
    )?;

    assert_eq!(room_of(&batch, &mentioned).state, None);
    Ok(())
}

#[test]
fn selectors_prove_only_the_events_they_name() -> TestResult {
    let mut connection = rooms_connection(None);
    let (_, batch) = turn(
        &mut connection,
        answer_with("1", vec![(room(1), entry(Some(true)))]),
    )?;
    let coverage = coverage_of(&batch, &room(1));

    let me = common::me();
    assert!(coverage.missing_means_absent(&StateEventType::RoomMember, me.as_str()));
    assert!(coverage.missing_means_absent(&StateEventType::SpaceChild, "!any:localhost"));
    assert!(
        !coverage.missing_means_absent(&StateEventType::RoomMember, some_user().as_str()),
        "$LAZY brings the members the server chooses"
    );
    assert!(!coverage.missing_means_absent(&StateEventType::RoomName, "some key"));
    assert!(!coverage.missing_means_absent(&StateEventType::RoomThirdPartyInvite, ""));
    Ok(())
}
