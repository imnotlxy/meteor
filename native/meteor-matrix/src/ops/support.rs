//! What the operations share.

use crate::accounts::Account;
use crate::runtime::{MembersError, Session, reload_members};
use meteor_dto::{ErrorCode, HubError};
use meteor_net::{NetError, SendOptions};
use meteor_store::StoreError;
use ruma::{
    OwnedEventId, OwnedMxcUri, OwnedRoomId, OwnedUserId, RoomId, UserId,
    api::client::{media::create_content, state::send_state_event},
    events::{AnyStateEventContent, StateEventType, room::member::MembershipState},
    serde::Raw,
};
use serde_json::Value;
use std::sync::Arc;

/// Why a request and what follows from it did not go through.
#[derive(Debug, thiserror::Error)]
pub(super) enum StepError {
    #[error(transparent)]
    Net(#[from] NetError),
    #[error(transparent)]
    Store(#[from] StoreError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("the session has ended")]
    SessionEnded,
}

impl StepError {
    pub(super) fn to_hub(&self, context: &str) -> HubError {
        match self {
            Self::Net(error) => error.to_hub(context),
            Self::SessionEnded => not_logged_in(),
            other => HubError::new(ErrorCode::Unknown, format!("{context}: {other}")),
        }
    }
}

pub(super) fn session_of(account: &Account) -> Result<Arc<Session>, HubError> {
    account.session().ok_or_else(not_logged_in)
}

pub(super) fn own_user(session: &Session) -> Result<OwnedUserId, HubError> {
    session
        .net
        .meta()
        .map(|meta| meta.user_id.clone())
        .ok_or_else(not_logged_in)
}

fn not_logged_in() -> HubError {
    HubError::new(ErrorCode::SessionEnded, "Not logged in")
}

pub(super) fn store_failure(error: StoreError) -> HubError {
    HubError::new(ErrorCode::Unknown, error.to_string())
}

pub(super) fn parse_room(room_id: &str) -> Result<OwnedRoomId, HubError> {
    RoomId::parse(room_id).map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))
}

pub(super) fn parse_user(user_id: &str) -> Result<OwnedUserId, HubError> {
    UserId::parse(user_id.trim())
        .map_err(|error| HubError::invalid(format!("Invalid user id: {error}")))
}

/// The user's membership of a room the store knows.
pub(super) async fn known_membership(
    session: &Session,
    room_id: &RoomId,
) -> Result<MembershipState, HubError> {
    session
        .rooms
        .membership(room_id.to_owned())
        .await
        .map_err(store_failure)?
        .ok_or_else(|| HubError::not_found(format!("Room {room_id} is not known")))
}

/// A room the user is joined to. Any other membership is `Forbidden`.
pub(super) async fn joined_room(session: &Session, room_id: &str) -> Result<OwnedRoomId, HubError> {
    let room_id = parse_room(room_id)?;
    if known_membership(session, &room_id).await? != MembershipState::Join {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            format!("Not joined to room {room_id}"),
        ));
    }
    Ok(room_id)
}

/// A room in which the user's membership is `expected`, as an invite to
/// accept: any other means that the request no longer applies.
pub(super) async fn room_in_state(
    session: &Session,
    room_id: &str,
    expected: MembershipState,
) -> Result<OwnedRoomId, HubError> {
    let room_id = parse_room(room_id)?;
    let membership = known_membership(session, &room_id).await?;
    if membership != expected {
        return Err(HubError::invalid(format!(
            "The membership in room {room_id} is {membership}, not {expected}"
        )));
    }
    Ok(room_id)
}

/// `work`, unless the account ends first: nothing else ends what waits for as
/// long as the server asks.
pub(super) async fn while_running<T>(
    account: &Account,
    work: impl Future<Output = T>,
) -> Result<T, HubError> {
    account
        .tasks()
        .token()
        .run_until_cancelled(work)
        .await
        .ok_or_else(not_logged_in)
}

/// Makes what the store says of the room's members true before it is relied
/// on: sync brings only some of them.
pub(super) async fn complete_members(
    account: &Account,
    session: &Session,
    room_id: &RoomId,
    failure: &str,
) -> Result<(), HubError> {
    if session
        .rooms
        .members_complete(room_id)
        .await
        .map_err(store_failure)?
    {
        return Ok(());
    }
    let options = SendOptions::waiting_out_rate_limits();
    while_running(account, reload_members(session, room_id, options))
        .await?
        .map_err(|error| members_failure(error, failure))
}

pub(super) fn members_failure(error: MembersError, failure: &str) -> HubError {
    match error {
        MembersError::Net(error) => error.to_hub(failure),
        other => HubError::new(ErrorCode::Unknown, other.to_string()),
    }
}

/// The server took a change of the members that sync has yet to bring. Who
/// gets the keys of the next message can't go by the stored list from here on.
/// Somebody who left must not get them, so the key they have goes as well;
/// somebody new just gets the current one.
pub(super) async fn members_changed(
    session: &Session,
    room_id: &RoomId,
    somebody_left: bool,
) -> Result<(), MembersError> {
    let gates = session.send.gates();
    let _key_turn = gates.key_turn(room_id).await;
    session.rooms.mark_members_outdated(room_id).await?;
    if somebody_left {
        session.crypto.discard_room_key(room_id).await?;
    }
    Ok(())
}

/// The server took a change of the members, which fetching them shows without
/// waiting for sync. The change stands either way, and the next one to need
/// the members fetches them again.
pub(super) async fn reload_after_change(session: &Session, room_id: &RoomId) {
    if let Err(error) = reload_members(session, room_id, SendOptions::default()).await {
        eprintln!("meteor: reloading the members of {room_id} failed: {error}");
    }
}

/// Sends a state event and takes it in, so that whoever asked sees the change
/// when this returns.
pub(super) async fn send_state(
    session: &Session,
    room_id: &RoomId,
    event_type: StateEventType,
    state_key: &str,
    content: Value,
) -> Result<OwnedEventId, StepError> {
    let asked = session
        .rooms
        .state_asked(room_id, event_type.clone(), state_key)
        .await?;
    let raw = Raw::<AnyStateEventContent>::from_json_string(content.to_string())?;
    let request = send_state_event::v3::Request::new_raw(
        room_id.to_owned(),
        event_type,
        state_key.to_owned(),
        raw,
    );
    let event_id = session.send_waiting_out_limits(request).await?.event_id;
    let own_user = own_user(session).map_err(|_| StepError::SessionEnded)?;
    let sent = asked.sent_event(&event_id, &own_user, &content)?;
    session
        .rooms
        .accept_sent_state(room_id, asked, event_id.clone(), sent)
        .await?;
    Ok(event_id)
}

/// An avatar handed over without a type is taken for a JPEG.
pub(super) fn avatar_mime(content_type: Option<&str>) -> Result<mime::Mime, HubError> {
    content_type
        .unwrap_or("image/jpeg")
        .parse::<mime::Mime>()
        .map_err(|error| HubError::invalid(format!("Invalid avatar content type: {error}")))
}

pub(super) async fn upload_avatar(
    session: &Session,
    content_type: Option<&str>,
    data: Vec<u8>,
    failure: &str,
) -> Result<OwnedMxcUri, HubError> {
    let content_type = avatar_mime(content_type)?;
    let mut request = create_content::v3::Request::new(data);
    request.content_type = Some(content_type.to_string());
    let response = session.send_waiting_out_limits(request).await;
    Ok(response.map_err(|error| error.to_hub(failure))?.content_uri)
}

/// The text without what surrounds it, unless nothing is left.
pub(super) fn trimmed_non_empty(text: Option<String>) -> Option<String> {
    let text = text?;
    let trimmed = text.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

#[cfg(test)]
mod tests {
    use super::avatar_mime;

    #[test]
    fn an_avatar_without_a_type_is_taken_for_a_jpeg() {
        assert_eq!(avatar_mime(None).ok(), Some(mime::IMAGE_JPEG));
        assert_eq!(avatar_mime(Some("image/png")).ok(), Some(mime::IMAGE_PNG));
        assert!(avatar_mime(Some("no type")).is_err());
    }
}
