//! Requests to join a room ("knocks") as the store knows them.

use super::{RoomsModel, state};
use meteor_store::{MetaKey, ReadTx, ReplayableTx, StoreError};
use ruma::{
    OwnedEventId, OwnedMxcUri, OwnedRoomId, OwnedUserId, RoomId,
    events::{
        StateEventType,
        room::{
            join_rules::{JoinRule, RoomJoinRulesEventContent},
            member::{MembershipState, RoomMemberEventContent},
            power_levels::RoomPowerLevels,
        },
    },
};
use std::collections::{BTreeMap, BTreeSet};

/// A member waiting to be let in.
#[derive(Debug, Clone)]
pub struct PendingKnock {
    pub event_id: OwnedEventId,
    pub user_id: OwnedUserId,
    pub display_name: Option<String>,
    pub avatar: Option<OwnedMxcUri>,
    pub reason: Option<String>,
    pub timestamp_millis: Option<u64>,
    pub is_seen: bool,
}

/// What decides which requests to join a room shows.
pub struct RoomKnocks {
    pub accepts_knocks: bool,
    pub power_levels: RoomPowerLevels,
    pub pending: Vec<PendingKnock>,
}

pub(crate) type SeenKnocks = BTreeMap<OwnedRoomId, BTreeSet<OwnedEventId>>;

fn seen_knocks(tx: &ReadTx<'_>) -> Result<SeenKnocks, StoreError> {
    let stored = tx.meta(MetaKey::SeenKnocks)?;
    Ok(stored
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default())
}

fn pending_of(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<Vec<PendingKnock>, StoreError> {
    let seen = seen_knocks(tx)?.remove(room_id).unwrap_or_default();
    let rows = tx.state_events_of_type(room_id, &StateEventType::RoomMember)?;
    Ok(rows
        .into_iter()
        .filter_map(|row| {
            let content: RoomMemberEventContent = row.raw.get_field("content").ok()??;
            if content.membership != MembershipState::Knock {
                return None;
            }
            Some(PendingKnock {
                user_id: row.state_key.parse().ok()?,
                display_name: content.displayname,
                avatar: content.avatar_url,
                reason: content.reason,
                timestamp_millis: row.raw.get_field::<u64>("origin_server_ts").ok().flatten(),
                is_seen: seen.contains(&row.event_id),
                event_id: row.event_id,
            })
        })
        .collect())
}

pub(crate) fn store_seen_knocks(
    tx: &mut ReplayableTx<'_>,
    seen: &SeenKnocks,
) -> Result<(), StoreError> {
    match serde_json::to_vec(seen) {
        Ok(bytes) => tx.set_meta(MetaKey::SeenKnocks, &bytes),
        Err(error) => {
            eprintln!("meteor: keeping the requests seen failed: {error}");
            Ok(())
        }
    }
}

impl RoomsModel {
    pub async fn knocks(&self, room_id: &RoomId) -> Result<RoomKnocks, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| {
                let join_rules = state::content::<RoomJoinRulesEventContent>(
                    tx,
                    &room_id,
                    &StateEventType::RoomJoinRules,
                    "",
                )?;
                Ok(RoomKnocks {
                    accepts_knocks: join_rules.is_some_and(|content| {
                        matches!(
                            content.join_rule,
                            JoinRule::Knock | JoinRule::KnockRestricted(_)
                        )
                    }),
                    power_levels: state::power_levels(tx, &room_id)?,
                    pending: pending_of(tx, &room_id)?,
                })
            })
            .await
    }

    /// Marks the knocks of `users` as seen. A later knock by the same user is
    /// a new one, so what is kept are the events, and only those still
    /// pending.
    pub async fn mark_knocks_seen(
        &self,
        room_id: &RoomId,
        users: BTreeSet<OwnedUserId>,
    ) -> Result<(), StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .write_replayable(move |tx| {
                let pending = pending_of(tx, &room_id)?;
                let mut seen = seen_knocks(tx)?;
                let kept = pending
                    .into_iter()
                    .filter(|knock| knock.is_seen || users.contains(&knock.user_id));
                let kept: BTreeSet<_> = kept.map(|knock| knock.event_id).collect();
                if kept.is_empty() {
                    seen.remove(&room_id);
                } else {
                    seen.insert(room_id, kept);
                }
                store_seen_knocks(tx, &seen)
            })
            .await
    }
}
