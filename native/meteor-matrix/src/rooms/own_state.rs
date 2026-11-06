//! State events this client sent, taken in as soon as the server has them:
//! what the user just changed shows without waiting for sync.

use super::{RoomsModel, accepted::AcceptedWrite, apply, state};
use meteor_store::{MemberRow, ReplayableTx, StateRow, StoreError};
use ruma::{
    EventId, MilliSecondsSinceUnixEpoch, OwnedEventId, RoomId, UserId,
    events::{
        AnySyncStateEvent, StateEventType,
        room::{avatar::RoomAvatarEventContent, member::RoomMemberEventContent},
    },
    serde::Raw,
};
use serde_json::{Value, json};
use std::collections::BTreeSet;

/// What the store held of a state event before a change of it went out.
#[derive(Debug)]
pub struct StateAsked {
    event_type: StateEventType,
    state_key: String,
    event_id: Option<OwnedEventId>,
}

impl RoomsModel {
    /// Whether the user's power level lets them send this kind of state.
    pub async fn may_send_state(
        &self,
        room_id: &RoomId,
        event_type: StateEventType,
    ) -> Result<bool, StoreError> {
        let own_user = self.user_id.clone();
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| {
                Ok(state::power_levels(tx, &room_id)?.user_can_send_state(&own_user, event_type))
            })
            .await
    }

    /// To be taken before a state event goes out, for
    /// [`Self::accept_sent_state`].
    pub async fn state_asked(
        &self,
        room_id: &RoomId,
        event_type: StateEventType,
        state_key: &str,
    ) -> Result<StateAsked, StoreError> {
        let room_id = room_id.to_owned();
        let state_key = state_key.to_owned();
        self.store
            .read(move |tx| {
                let stored = tx.state_event(&room_id, &event_type, &state_key)?;
                Ok(StateAsked {
                    event_type,
                    state_key,
                    event_id: stored.map(|row| row.event_id),
                })
            })
            .await
    }

    /// The server took `content` as `event_id`. Should sync have moved on
    /// since `asked`, it knows better. A room turning encrypted is left for
    /// sync to find out as well, which is what makes the crypto side follow.
    pub async fn accept_sent_state(
        &self,
        room_id: &RoomId,
        asked: StateAsked,
        event_id: OwnedEventId,
        raw: Raw<AnySyncStateEvent>,
    ) -> Result<(), StoreError> {
        let row = StateRow {
            room_id: room_id.to_owned(),
            event_type: asked.event_type,
            state_key: asked.state_key,
            event_id,
            raw,
        };
        let replaced = asked.event_id;
        let writes = self.accepted.clone();
        let accepted = self
            .store
            .write_replayable(move |tx| {
                let taken = take_in_state(tx, &row, &replaced)?;
                if taken {
                    let room_id = row.room_id.clone();
                    writes.note(&room_id, AcceptedWrite::State { row, replaced });
                }
                Ok(taken)
            })
            .await?;
        if accepted {
            self.refresh(BTreeSet::from([room_id.to_owned()])).await?;
        }
        Ok(())
    }
}

impl StateAsked {
    /// The event the server made of `content`, as sync would bring it.
    pub fn sent_event(
        &self,
        event_id: &EventId,
        sender: &UserId,
        content: &Value,
    ) -> Result<Raw<AnySyncStateEvent>, serde_json::Error> {
        Raw::from_json_string(
            json!({
                "type": self.event_type.to_string(),
                "state_key": self.state_key,
                "event_id": event_id,
                "sender": sender,
                "origin_server_ts": MilliSecondsSinceUnixEpoch::now(),
                "content": content,
            })
            .to_string(),
        )
    }
}

/// What the rows hold of the state event, which they would otherwise only
/// get from sync.
/// Stores `row` if the event it replaced is still the one stored, and tells if
/// it did: anything else is sync having moved on, and it knows better.
pub(super) fn take_in_state(
    tx: &mut ReplayableTx<'_>,
    row: &StateRow,
    replaced: &Option<OwnedEventId>,
) -> Result<bool, StoreError> {
    let stored = tx.state_event(&row.room_id, &row.event_type, &row.state_key)?;
    if stored.map(|stored| stored.event_id) != *replaced {
        return Ok(false);
    }
    tx.put_state_event(row)?;
    follow_state(tx, row)?;
    Ok(true)
}

fn follow_state(tx: &mut ReplayableTx<'_>, state: &StateRow) -> Result<(), StoreError> {
    match state.event_type {
        StateEventType::RoomAvatar => {
            if let Some(mut room) = tx.room(&state.room_id)? {
                let content = state.raw.get_field::<RoomAvatarEventContent>("content");
                room.avatar = content.ok().flatten().and_then(|content| content.url);
                tx.put_room(&room)?;
            }
        }
        StateEventType::RoomPowerLevels => {
            let power_levels = state::power_levels(tx, &state.room_id)?;
            for mut member in tx.members(&state.room_id)? {
                member.power = apply::power_of(&power_levels, &member.user_id);
                tx.put_member(&member)?;
            }
        }
        StateEventType::RoomMember => {
            let Ok(user_id) = UserId::parse(&state.state_key) else {
                return Ok(());
            };
            let Ok(Some(content)) = state.raw.get_field::<RoomMemberEventContent>("content") else {
                return Ok(());
            };
            let power_levels = state::power_levels(tx, &state.room_id)?;
            tx.put_member(&MemberRow {
                room_id: state.room_id.clone(),
                power: apply::power_of(&power_levels, &user_id),
                user_id,
                membership: content.membership,
                display_name: content.displayname,
                avatar: content.avatar_url,
            })?;
        }
        _ => {}
    }
    Ok(())
}
