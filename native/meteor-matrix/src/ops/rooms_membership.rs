//! Taking part in rooms: inviting, accepting and turning down invites,
//! leaving, and reporting.

use super::direct::mark_direct;
use super::support::{
    StepError, complete_members, joined_room, members_changed, members_failure, own_user,
    parse_room, parse_user, room_in_state, session_of, store_failure,
};
use crate::accounts::{Account, AccountEvent};
use crate::runtime::Session;
use futures_util::{StreamExt, stream};
use meteor_dto::{HubError, OwnMembershipData, SpaceRoomMembershipData};
use meteor_net::{NetError, SendOptions};
use ruma::{
    OwnedRoomId, RoomId,
    api::{
        client::{
            membership::{forget_room, invite_user, join_room_by_id, leave_room as leave_request},
            room::report_room as report_request,
        },
        error::ErrorKind,
    },
    events::room::member::MembershipState,
};
use std::sync::Arc;

const LEAVING_AT_ONCE: usize = 5;

pub async fn invite_user_to_room(
    account: &Arc<Account>,
    room_id: &str,
    user_id: &str,
) -> Result<(), HubError> {
    let user_id = parse_user(user_id)?;
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let recipient =
        invite_user::v3::InvitationRecipient::UserId(invite_user::v3::InviteUserId::new(user_id));
    let request = invite_user::v3::Request::new(room_id.clone(), recipient);
    session
        .send_waiting_out_limits(request)
        .await
        .map_err(|error| error.to_hub("Failed to invite user"))?;
    members_changed(&session, &room_id, false)
        .await
        .map_err(|error| members_failure(error, "Failed to invite user"))
}

pub async fn accept_room_invite(account: &Arc<Account>, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = room_in_state(&session, room_id, MembershipState::Invite).await?;
    let is_direct = session
        .rooms
        .is_direct(&room_id)
        .await
        .map_err(store_failure)?;
    let request = join_room_by_id::v3::Request::new(room_id.clone());
    session
        .send_until_answered(request)
        .await
        .map_err(|error| error.to_hub("Failed to accept invite"))?;
    finish_join(account, &session, &room_id).await?;
    if is_direct {
        keep_direct(account, &session, &room_id).await;
    }
    Ok(())
}

/// The server took the join: it counts from here on, not only once sync says.
pub(super) async fn finish_join(
    account: &Account,
    session: &Session,
    room_id: &RoomId,
) -> Result<(), HubError> {
    session
        .rooms
        .mark_joined(room_id)
        .await
        .map_err(store_failure)?;
    tell_membership(account, room_id, SpaceRoomMembershipData::Joined);
    Ok(())
}

/// An invite to a direct chat turns into an entry of the user's own `m.direct`
/// only here. The room is joined by now, which this can't take back.
async fn keep_direct(account: &Account, session: &Session, room_id: &RoomId) {
    let marking = async {
        let failure = "Failed to load direct chat members";
        complete_members(account, session, room_id, failure)
            .await
            .map_err(|error| error.message)?;
        let own_user = own_user(session).map_err(|error| error.message)?;
        let others = session.rooms.others_active(room_id, &own_user).await;
        let others = others.map_err(|error| error.to_string())?;
        let options = SendOptions::until_cancelled();
        mark_direct(session, room_id, &others, options)
            .await
            .map_err(|error: StepError| error.to_string())
    };
    let token = account.tasks().token();
    if let Some(Err(error)) = token.run_until_cancelled(marking).await {
        eprintln!("meteor: {room_id} could not be kept as a direct chat: {error}");
    }
}

pub(super) fn tell_membership(
    account: &Account,
    room_id: &RoomId,
    membership: SpaceRoomMembershipData,
) {
    account.emit(AccountEvent::OwnMembershipChanged(OwnMembershipData {
        room_id: room_id.to_string(),
        membership,
    }));
}

pub async fn reject_room_invite(account: &Arc<Account>, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = room_in_state(&session, room_id, MembershipState::Invite).await?;
    leave_with_predecessors(account, &session, &room_id, "Failed to reject invite").await
}

pub async fn leave_room(account: &Arc<Account>, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    leave_with_predecessors(account, &session, &room_id, "Failed to leave room").await
}

/// Leaving a room leaves what it replaced too, which would otherwise come back
/// in its place. Only the room asked for can fail the command.
pub(super) async fn leave_with_predecessors(
    account: &Account,
    session: &Session,
    room_id: &RoomId,
    failure: &str,
) -> Result<(), HubError> {
    let chain = session
        .rooms
        .with_predecessors(room_id)
        .await
        .map_err(store_failure)?;
    let leaving = chain.into_iter().filter(|(_, membership)| {
        matches!(
            membership,
            MembershipState::Join | MembershipState::Invite | MembershipState::Knock
        )
    });
    let mut left = stream::iter(leaving.map(|(room, membership)| async move {
        let outcome = leave_one(account, session, &room, &membership).await;
        (room, outcome)
    }))
    .buffer_unordered(LEAVING_AT_ONCE);
    let mut outcome = Ok(());
    while let Some((room, left)) = left.next().await {
        match left {
            Ok(()) => {}
            Err(error) if room == room_id => outcome = Err(error.to_hub(failure)),
            Err(error) => eprintln!("meteor: leaving the older room {room} failed: {error}"),
        }
    }
    outcome
}

pub(super) async fn leave_one(
    account: &Account,
    session: &Session,
    room_id: &OwnedRoomId,
    membership: &MembershipState,
) -> Result<(), StepError> {
    let request = leave_request::v3::Request::new(room_id.clone());
    match session.send_waiting_out_limits(request).await {
        Ok(_) => {}
        Err(error) if not_allowed_to_leave(&error) => {
            eprintln!("meteor: the server does not let {room_id} be left: {error}");
        }
        Err(error) => return Err(error.into()),
    }
    session.rooms.mark_left(room_id).await?;
    session.timelines.forget_room(room_id);
    tell_membership(account, room_id, SpaceRoomMembershipData::Left);
    if *membership == MembershipState::Invite {
        forget_invite(session, room_id).await;
    }
    Ok(())
}

/// A user the server won't let leave has nothing left to do there, which is
/// what they came for.
fn not_allowed_to_leave(error: &NetError) -> bool {
    matches!(error.api_kind(), Some(ErrorKind::Forbidden))
}

/// A declined invite leaves nothing to come back to. The room is left either
/// way, so a failure here only leaves a row nobody sees.
async fn forget_invite(session: &Session, room_id: &OwnedRoomId) {
    let request = forget_room::v3::Request::new(room_id.clone());
    if let Err(error) = session.net.send(request).await {
        eprintln!("meteor: forgetting {room_id} failed: {error}");
        return;
    }
    if let Err(error) = session.rooms.forget_room(room_id.clone()).await {
        eprintln!("meteor: forgetting {room_id} failed: {error}");
    }
}

/// Needs no membership and no room held locally: a declined invite may
/// already be gone.
pub async fn report_room(
    account: &Arc<Account>,
    room_id: &str,
    reason: &str,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let request = report_request::v3::Request::new(parse_room(room_id)?, reason.trim().to_owned());
    session
        .send_waiting_out_limits(request)
        .await
        .map_err(|error| error.to_hub("Failed to report room"))?;
    Ok(())
}

#[cfg(test)]
#[path = "rooms_membership_tests.rs"]
mod tests;
