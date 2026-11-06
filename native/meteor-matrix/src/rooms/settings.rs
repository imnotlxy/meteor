//! What the room's details and security pages show, as far as the store knows
//! it: everything else takes asking the server.

use super::{
    RoomsModel,
    account::AccountView,
    list, name,
    state::{self, RoomStateView},
    upgrades,
};
use meteor_dto::{
    RoomProfilePermissionsData, RoomSecurityPermissionsData, RoomSummaryData, SpaceChoiceData,
};
use meteor_store::{ReadTx, RoomEncryption, RoomRow as StoredRoom, StoreError};
use ruma::{
    OwnedRoomAliasId, OwnedRoomId, OwnedServerName, RoomId, RoomVersionId, UserId,
    events::{
        StateEventType,
        room::{
            history_visibility::{HistoryVisibility, RoomHistoryVisibilityEventContent},
            join_rules::{JoinRule, RoomJoinRulesEventContent},
            member::MembershipState,
            power_levels::RoomPowerLevels,
            topic::RoomTopicEventContent,
        },
    },
};
use serde_json::Value;

/// The room's details page without what only the server knows.
pub struct RoomDetails {
    pub summary: RoomSummaryData,
    pub explicit_name: Option<String>,
    pub canonical_alias: Option<OwnedRoomAliasId>,
    pub topic: Option<String>,
    pub room_avatar_url: Option<String>,
    pub is_encrypted: bool,
    pub joined_members_count: u64,
    pub my_room_nickname: Option<String>,
    pub profile_permissions: RoomProfilePermissionsData,
    /// What an upgrade would start from, when the user may upgrade the room.
    pub upgradable_version: Option<RoomVersionId>,
}

/// The room's security page without what only the server knows.
pub struct RoomSecurity {
    pub join_rule: Option<JoinRule>,
    pub supports_restricted: bool,
    pub history_visibility: HistoryVisibility,
    /// `None` until something told, as right after joining.
    pub is_encrypted: Option<bool>,
    pub addresses: RoomAddresses,
    pub joined_spaces: Vec<SpaceChoiceData>,
    pub permissions: RoomSecurityPermissionsData,
}

/// The room's own record of its addresses.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RoomAddresses {
    pub canonical_alias: Option<OwnedRoomAliasId>,
    pub alt_aliases: Vec<OwnedRoomAliasId>,
}

/// The room that replaced another one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SuccessorRoom {
    pub room_id: OwnedRoomId,
    pub is_joined: bool,
    /// Whoever upgraded the room certainly is in the new one, and so is their
    /// server.
    pub via: Option<OwnedServerName>,
}

fn profile_permissions(
    power_levels: &RoomPowerLevels,
    user: &UserId,
) -> RoomProfilePermissionsData {
    let can_send = |event_type| power_levels.user_can_send_state(user, event_type);
    RoomProfilePermissionsData {
        can_edit_name: can_send(StateEventType::RoomName),
        can_edit_topic: can_send(StateEventType::RoomTopic),
        can_edit_avatar: can_send(StateEventType::RoomAvatar),
    }
}

fn security_permissions(
    power_levels: &RoomPowerLevels,
    user: &UserId,
) -> RoomSecurityPermissionsData {
    let can_send = |event_type| power_levels.user_can_send_state(user, event_type);
    RoomSecurityPermissionsData {
        can_change_join_rule: can_send(StateEventType::RoomJoinRules),
        can_change_history_visibility: can_send(StateEventType::RoomHistoryVisibility),
        can_enable_encryption: can_send(StateEventType::RoomEncryption),
        can_change_main_address: can_send(StateEventType::RoomCanonicalAlias),
    }
}

/// What is known of a room's encryption. The state row comes first:
/// encryption just enabled here stands there, while the room's flag waits for
/// sync.
pub(crate) fn stored_encryption(
    tx: &ReadTx<'_>,
    room: &StoredRoom,
) -> Result<RoomEncryption, StoreError> {
    let state = tx.state_event(&room.room_id, &StateEventType::RoomEncryption, "")?;
    Ok(if state.is_some() {
        RoomEncryption::Encrypted
    } else {
        room.encryption
    })
}

pub(crate) fn is_known_encrypted(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<bool, StoreError> {
    Ok(match tx.room(room_id)? {
        Some(room) => stored_encryption(tx, &room)? == RoomEncryption::Encrypted,
        None => false,
    })
}

/// A room nothing is known of may well be encrypted, which is what counts
/// where taking it for clear would let unprotected content pass.
pub(crate) fn is_known_clear(tx: &ReadTx<'_>, room_id: &RoomId) -> Result<bool, StoreError> {
    Ok(match tx.room(room_id)? {
        Some(room) => stored_encryption(tx, &room)? == RoomEncryption::NotEncrypted,
        None => false,
    })
}

fn joined_spaces(tx: &ReadTx<'_>, own_user: &UserId) -> Result<Vec<SpaceChoiceData>, StoreError> {
    let mut spaces = Vec::new();
    for room in tx.rooms()? {
        if room.membership == MembershipState::Join && room.is_space {
            let view = RoomStateView::read(tx, &room.room_id, &room.membership)?;
            spaces.push(SpaceChoiceData {
                name: name::display_name(tx, &room, &view, own_user)?,
                room_id: room.room_id.to_string(),
            });
        }
    }
    spaces.sort_by_cached_key(|space| space.name.to_lowercase());
    Ok(spaces)
}

fn addresses_of(view: &RoomStateView) -> RoomAddresses {
    view.canonical_alias
        .as_ref()
        .map(|content| RoomAddresses {
            canonical_alias: content.alias.clone(),
            alt_aliases: content.alt_aliases.clone(),
        })
        .unwrap_or_default()
}

impl RoomsModel {
    pub async fn room_details(
        &self,
        room_id: OwnedRoomId,
    ) -> Result<Option<RoomDetails>, StoreError> {
        let own_user = self.user_id.clone();
        let rules = self.rules.clone();
        self.store
            .read(move |tx| {
                let Some(room) = tx.room(&room_id)? else {
                    return Ok(None);
                };
                let account = AccountView::read(tx, &own_user)?;
                let Some(summary) = list::summary(tx, &room, rules.as_ref(), &account)? else {
                    return Ok(None);
                };
                let view = RoomStateView::read(tx, &room_id, &room.membership)?;
                let power_levels = state::power_levels(tx, &room_id)?;
                let topic = state::content::<RoomTopicEventContent>(
                    tx,
                    &room_id,
                    &StateEventType::RoomTopic,
                    "",
                )?;
                let may_upgrade = view.tombstone.is_none()
                    && power_levels.user_can_send_state(&own_user, StateEventType::RoomTombstone);
                let upgradable_version = view
                    .create
                    .as_ref()
                    .filter(|_| may_upgrade)
                    .map(|create| create.room_version.clone());
                Ok(Some(RoomDetails {
                    explicit_name: view.name.clone().filter(|name| !name.trim().is_empty()),
                    canonical_alias: addresses_of(&view).canonical_alias,
                    topic: topic
                        .map(|content| content.topic)
                        .filter(|topic| !topic.trim().is_empty()),
                    room_avatar_url: room.avatar.as_ref().map(ToString::to_string),
                    is_encrypted: stored_encryption(tx, &room)? == RoomEncryption::Encrypted,
                    joined_members_count: room.joined_count,
                    my_room_nickname: tx
                        .member(&room_id, &own_user)?
                        .and_then(|member| member.display_name),
                    profile_permissions: profile_permissions(&power_levels, &own_user),
                    upgradable_version,
                    summary,
                }))
            })
            .await
    }

    pub async fn room_security(
        &self,
        room_id: OwnedRoomId,
    ) -> Result<Option<RoomSecurity>, StoreError> {
        let own_user = self.user_id.clone();
        self.store
            .read(move |tx| {
                let Some(room) = tx.room(&room_id)? else {
                    return Ok(None);
                };
                let view = RoomStateView::read(tx, &room_id, &room.membership)?;
                let join_rule = state::content::<RoomJoinRulesEventContent>(
                    tx,
                    &room_id,
                    &StateEventType::RoomJoinRules,
                    "",
                )?;
                let history_visibility = state::content::<RoomHistoryVisibilityEventContent>(
                    tx,
                    &room_id,
                    &StateEventType::RoomHistoryVisibility,
                    "",
                )?;
                let rules = view
                    .create
                    .as_ref()
                    .and_then(|create| create.room_version.rules());
                let encryption = stored_encryption(tx, &room)?;
                Ok(Some(RoomSecurity {
                    join_rule: join_rule.map(|content| content.join_rule),
                    supports_restricted: rules
                        .is_some_and(|rules| rules.authorization.restricted_join_rule),
                    history_visibility: history_visibility
                        .map_or(HistoryVisibility::Shared, |content| {
                            content.history_visibility
                        }),
                    is_encrypted: match encryption {
                        RoomEncryption::Encrypted => Some(true),
                        RoomEncryption::NotEncrypted => Some(false),
                        RoomEncryption::Unknown => None,
                    },
                    addresses: addresses_of(&view),
                    joined_spaces: joined_spaces(tx, &own_user)?,
                    permissions: security_permissions(
                        &state::power_levels(tx, &room_id)?,
                        &own_user,
                    ),
                }))
            })
            .await
    }

    pub async fn addresses(&self, room_id: OwnedRoomId) -> Result<RoomAddresses, StoreError> {
        self.store
            .read(move |tx| {
                let membership = tx
                    .room(&room_id)?
                    .map_or(MembershipState::Leave, |room| room.membership);
                Ok(addresses_of(&RoomStateView::read(
                    tx,
                    &room_id,
                    &membership,
                )?))
            })
            .await
    }

    /// The content of the user's own member event, which a change of their
    /// name in the room has to keep the rest of.
    pub async fn own_member_content(
        &self,
        room_id: OwnedRoomId,
    ) -> Result<Option<Value>, StoreError> {
        let own_user = self.user_id.to_string();
        self.store
            .read(move |tx| {
                let member = tx.state_event(&room_id, &StateEventType::RoomMember, &own_user)?;
                Ok(member.and_then(|row| row.raw.get_field("content").ok().flatten()))
            })
            .await
    }

    /// The room that replaced `room_id`, if one did.
    pub async fn successor(&self, room_id: &RoomId) -> Result<Option<SuccessorRoom>, StoreError> {
        let room_id = room_id.to_owned();
        self.store
            .read(move |tx| {
                let Some(room) = tx.room(&room_id)? else {
                    return Ok(None);
                };
                let view = RoomStateView::read(tx, &room_id, &room.membership)?;
                let Some(successor) = upgrades::successor_of(&view) else {
                    return Ok(None);
                };
                let tombstone = tx.state_event(&room_id, &StateEventType::RoomTombstone, "")?;
                let sender = tombstone.and_then(|row| {
                    row.raw
                        .get_field::<ruma::OwnedUserId>("sender")
                        .ok()
                        .flatten()
                });
                Ok(Some(SuccessorRoom {
                    is_joined: tx
                        .room(&successor)?
                        .is_some_and(|room| room.membership == MembershipState::Join),
                    room_id: successor,
                    via: sender.map(|sender| sender.server_name().to_owned()),
                }))
            })
            .await
    }
}
