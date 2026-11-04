//! Looks up the room a command acts on, failing the same typed way in every
//! command: `Invalid` for a malformed ID, `NotFound` for a room the client
//! does not know, and per membership check below.

use matrix_sdk::{
    Client, Room, RoomState,
    ruma::{OwnedRoomId, RoomId},
};

use crate::error::{ErrorCode, HubError, HubResult};

pub(in crate::client) fn parse_room_id(room_id: &str) -> HubResult<OwnedRoomId> {
    RoomId::parse(room_id).map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))
}

/// A room the client knows of, whatever the user's membership in it.
pub(in crate::client) fn known_room(client: &Client, room_id: &str) -> HubResult<Room> {
    client
        .get_room(&parse_room_id(room_id)?)
        .ok_or_else(|| HubError::not_found(format!("Room {room_id} is not known")))
}

/// A room the user is joined to. Any other membership is `Forbidden`, as the
/// send queue reports a room that is not joined.
pub(in crate::client) fn joined_room(client: &Client, room_id: &str) -> HubResult<Room> {
    let room = known_room(client, room_id)?;
    if room.state() != RoomState::Joined {
        return Err(not_joined(&room));
    }
    Ok(room)
}

/// A room in which the user's membership is `state`, as an invite to accept;
/// any other membership means the request no longer applies: `Invalid`.
pub(in crate::client) fn room_in_state(
    client: &Client,
    room_id: &str,
    state: RoomState,
) -> HubResult<Room> {
    let room = known_room(client, room_id)?;
    if room.state() != state {
        return Err(HubError::invalid(format!(
            "The membership in room {room_id} is {:?}, not {state:?}",
            room.state()
        )));
    }
    Ok(room)
}

pub(in crate::client) fn not_joined(room: &Room) -> HubError {
    HubError::new(
        ErrorCode::Forbidden,
        format!("Not joined to room {}", room.room_id()),
    )
}

#[cfg(test)]
mod tests {
    use super::{joined_room, known_room, room_in_state};
    use crate::{
        client::{
            media::images::get_room_avatar,
            messages::actions::{OutgoingText, send_room_message},
            rooms::list::{set_room_direct, set_room_pinned},
            session::lifecycle::{MAIN_SESSION_TESTS, replace_client_for_tests},
            testing::homeserver::routed_client,
            timeline::TimelineTarget,
        },
        error::{ErrorCode, HubResult},
    };
    use matrix_sdk::RoomState;
    use std::{fmt::Debug, sync::Arc};

    const ROOM: &str = "!lookup:localhost";
    const MISSING: &str = "!missing:localhost";

    fn code<T: Debug>(result: HubResult<T>) -> ErrorCode {
        match result {
            Err(error) => error.code,
            Ok(value) => panic!("the lookup succeeded: {value:?}"),
        }
    }

    #[tokio::test]
    async fn lookups_fail_with_the_same_codes_everywhere() {
        let (client, _) = routed_client(ROOM, |_| None).await;

        assert!(known_room(&client, ROOM).is_ok());
        assert!(joined_room(&client, ROOM).is_ok());
        assert!(room_in_state(&client, ROOM, RoomState::Joined).is_ok());
        assert_eq!(code(known_room(&client, MISSING)), ErrorCode::NotFound);
        assert_eq!(code(joined_room(&client, MISSING)), ErrorCode::NotFound);
        assert_eq!(code(known_room(&client, "lookup")), ErrorCode::Invalid);
        assert_eq!(
            code(room_in_state(&client, ROOM, RoomState::Invited)),
            ErrorCode::Invalid
        );
    }

    /// These used to fail as `Unknown`, which the UI cannot explain.
    #[tokio::test]
    async fn commands_on_an_unknown_room_report_it_as_not_found() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, _) = routed_client(ROOM, |_| None).await;
        replace_client_for_tests(Some(Arc::new(client))).await;

        let pinned = set_room_pinned(MISSING, true).await;
        let avatar = get_room_avatar(MISSING, "mxc://localhost/avatar", 32, 32).await;
        let sent = send_room_message(
            TimelineTarget::room(MISSING),
            OutgoingText::plain("hello"),
            None,
        )
        .await;

        replace_client_for_tests(None).await;
        assert_eq!(code(pinned), ErrorCode::NotFound);
        assert_eq!(code(avatar), ErrorCode::NotFound);
        assert_eq!(code(sent), ErrorCode::NotFound);
    }

    /// Plain messages used to turn into `Unknown` errors on their own.
    #[tokio::test]
    async fn rejected_input_and_a_signed_out_session_keep_their_codes() {
        let _serial = MAIN_SESSION_TESTS.lock().await;
        let (client, _) = routed_client(ROOM, |_| None).await;
        replace_client_for_tests(Some(Arc::new(client))).await;
        let alone_as_direct = set_room_direct(ROOM, true).await;
        replace_client_for_tests(None).await;
        let signed_out = set_room_pinned(ROOM, true).await;

        assert_eq!(code(alone_as_direct), ErrorCode::Invalid);
        assert_eq!(code(signed_out), ErrorCode::SessionEnded);
    }
}
