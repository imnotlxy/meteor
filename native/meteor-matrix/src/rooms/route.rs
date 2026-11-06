//! The servers that route a room's ID, as the spec recommends for links: the
//! server of the most powerful member, then those most members are on.

use super::{RoomsModel, state};
use meteor_store::{ReadTx, StoreError};
use ruma::{
    Int, OwnedRoomAliasId, OwnedRoomId, OwnedServerName, RoomAliasId, RoomId, ServerName,
    events::{
        StateEventType,
        room::{
            canonical_alias::RoomCanonicalAliasEventContent, member::MembershipState,
            power_levels::UserPowerLevel, server_acl::RoomServerAclEventContent,
        },
    },
};
use std::collections::BTreeMap;

const MOST_SERVERS: usize = 3;
const LEVEL_WORTH_ROUTING_THROUGH: i64 = 50;

/// An IP address says nothing lasting of where a room lives.
fn can_route_through(server: &ServerName, acl: Option<&RoomServerAclEventContent>) -> bool {
    !server.is_ip_literal() && acl.is_none_or(|acl| acl.is_allowed(server))
}

fn route(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<Vec<OwnedServerName>, StoreError> {
    let acl = state::content::<RoomServerAclEventContent>(
        tx,
        room_id,
        &StateEventType::RoomServerAcl,
        "",
    )?;
    let power_levels = state::power_levels(tx, room_id)?;
    let mut population: BTreeMap<OwnedServerName, u64> = BTreeMap::new();
    let mut strongest: Option<(Int, OwnedServerName)> = None;
    for member in tx.members(room_id)? {
        if member.membership != MembershipState::Join {
            continue;
        }
        let server = member.user_id.server_name();
        if !can_route_through(server, acl.as_ref()) {
            continue;
        }
        *population.entry(server.to_owned()).or_default() += 1;
        if let UserPowerLevel::Int(level) = power_levels.for_user(&member.user_id)
            && level >= Int::from(LEVEL_WORTH_ROUTING_THROUGH as i32)
            && strongest
                .as_ref()
                .is_none_or(|(highest, _)| level > *highest)
        {
            strongest = Some((level, server.to_owned()));
        }
    }
    let mut servers: Vec<OwnedServerName> =
        strongest.into_iter().map(|(_, server)| server).collect();
    let mut by_population: Vec<_> = population.into_iter().collect();
    by_population.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    for (server, _) in by_population {
        if servers.len() == MOST_SERVERS {
            break;
        }
        if !servers.contains(&server) {
            servers.push(server);
        }
    }
    Ok(servers)
}

fn aliases_of(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<Vec<OwnedRoomAliasId>, StoreError> {
    let content = state::content::<RoomCanonicalAliasEventContent>(
        tx,
        room_id,
        &StateEventType::RoomCanonicalAlias,
        "",
    )?;
    Ok(content
        .map(|content| {
            content
                .alias
                .into_iter()
                .chain(content.alt_aliases)
                .collect()
        })
        .unwrap_or_default())
}

impl RoomsModel {
    pub async fn route(&self, room_id: &RoomId) -> Result<Vec<OwnedServerName>, StoreError> {
        let room_id = room_id.to_owned();
        self.store.read(move |tx| route(tx, &room_id)).await
    }

    /// The canonical alias first, then the others.
    pub async fn aliases(&self, room_id: &RoomId) -> Result<Vec<OwnedRoomAliasId>, StoreError> {
        let room_id = room_id.to_owned();
        self.store.read(move |tx| aliases_of(tx, &room_id)).await
    }

    pub async fn joined_room_with_alias(
        &self,
        alias: &RoomAliasId,
    ) -> Result<Option<OwnedRoomId>, StoreError> {
        let alias = alias.to_owned();
        self.store
            .read(move |tx| {
                for room in tx.rooms()? {
                    if room.membership == MembershipState::Join
                        && aliases_of(tx, &room.room_id)?.contains(&alias)
                    {
                        return Ok(Some(room.room_id));
                    }
                }
                Ok(None)
            })
            .await
    }

    /// The user's membership of each of the rooms the store has.
    pub async fn memberships(
        &self,
        rooms: Vec<OwnedRoomId>,
    ) -> Result<BTreeMap<OwnedRoomId, MembershipState>, StoreError> {
        self.store
            .read(move |tx| {
                let mut memberships = BTreeMap::new();
                for room_id in rooms {
                    if let Some(room) = tx.room(&room_id)? {
                        memberships.insert(room_id, room.membership);
                    }
                }
                Ok(memberships)
            })
            .await
    }
}
