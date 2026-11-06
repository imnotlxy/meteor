//! Which rooms are direct chats, kept in `m.direct`.

use super::locks::KeyedLocks;
use super::support::{
    StepError, complete_members, joined_room, own_user, session_of, store_failure,
};
use crate::accounts::Account;
use crate::runtime::Session;
use meteor_dto::{ErrorCode, HubError};
use meteor_net::SendOptions;
use ruma::{
    OwnedUserId, RoomId, UserId,
    api::client::config::{get_global_account_data, set_global_account_data},
    events::{GlobalAccountDataEventType, direct::DirectEventContent},
};
use std::sync::Arc;

/// Keeps direct chats from being created twice or lost.
#[derive(Default)]
pub struct DirectChatLocks {
    /// Held from looking for a chat with a user until the one created is
    /// marked, which can take long: a user's lock holds up nobody else.
    pub(super) targets: KeyedLocks<OwnedUserId>,
    /// Held while `m.direct` is read, changed and written back, which the
    /// server has no way of doing in one step.
    marking: tokio::sync::Mutex<()>,
}

/// Adds the room to `m.direct` under each of `users`.
pub(super) async fn mark_direct(
    session: &Session,
    room_id: &RoomId,
    users: &[OwnedUserId],
    options: SendOptions,
) -> Result<(), StepError> {
    change_direct(session, room_id, options, |content| {
        for user in users {
            let target: &UserId = user;
            let rooms = content.entry(target.into()).or_default();
            if !rooms.iter().any(|listed| listed == room_id) {
                rooms.push(room_id.to_owned());
            }
        }
    })
    .await
}

/// What sync last said of `m.direct` can be behind, and writing that back
/// would lose chats, so a change starts from the server's copy.
async fn change_direct(
    session: &Session,
    room_id: &RoomId,
    options: SendOptions,
    change: impl FnOnce(&mut DirectEventContent),
) -> Result<(), StepError> {
    let own_user = own_user(session).map_err(|_| StepError::SessionEnded)?;
    let _read_change_write = session.direct_chats.marking.lock().await;
    let fetch = get_global_account_data::v3::Request::new(
        own_user.clone(),
        GlobalAccountDataEventType::Direct,
    );
    let mut content = match session.net.send_with(fetch, options).await {
        Ok(response) => response
            .account_data
            .deserialize_as_unchecked::<DirectEventContent>()?,
        Err(error) if error.code() == ErrorCode::NotFound => DirectEventContent::default(),
        Err(error) => return Err(error.into()),
    };
    change(&mut content);
    let update = set_global_account_data::v3::Request::new(own_user, &content)?;
    session.net.send_with(update, options).await?;
    session.rooms.store_direct_chats(room_id, &content).await?;
    Ok(())
}

/// Only a room of two can turn direct: every other member becomes a target,
/// which means something one on one alone.
pub async fn set_room_direct(
    account: &Arc<Account>,
    room_id: &str,
    is_direct: bool,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let failure = "Failed to update direct message flag";
    let options = SendOptions::default();
    let changed = if is_direct {
        let active = session.rooms.active_count(&room_id).await;
        if active.map_err(store_failure)? != 2 {
            return Err(HubError::invalid(
                "Only rooms with exactly two members can be marked as direct",
            ));
        }
        complete_members(account, &session, &room_id, failure).await?;
        let others = session
            .rooms
            .others_active(&room_id, &own_user(&session)?)
            .await
            .map_err(store_failure)?;
        mark_direct(&session, &room_id, &others, options).await
    } else {
        change_direct(&session, &room_id, options, |content| {
            for rooms in content.values_mut() {
                rooms.retain(|listed| listed != &room_id);
            }
            content.retain(|_, rooms| !rooms.is_empty());
        })
        .await
    };
    changed.map_err(|error| error.to_hub(failure))
}
