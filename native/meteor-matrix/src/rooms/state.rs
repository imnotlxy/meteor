//! Reading room state as it stands: the stripped state of an invite, else the
//! stored state.

use meteor_store::{ReadTx, StateRow, StoreError, StrippedStateRow};
use ruma::{
    OwnedEventId, OwnedRoomId, OwnedUserId, RoomId, RoomVersionId,
    events::{
        RoomAccountDataEventType, StateEventType,
        room::{
            canonical_alias::RoomCanonicalAliasEventContent,
            member::MembershipState,
            name::RoomNameEventContent,
            power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent, RoomPowerLevelsSource},
            tombstone::RoomTombstoneEventContent,
        },
    },
    room::RoomType,
    room_version_rules::RoomVersionRules,
};
use serde::{Deserialize, de::DeserializeOwned};

/// The parts of `m.room.create` the list needs. Read by hand because the
/// content of newer room versions has fields the typed one does not carry.
#[derive(Clone, Debug, Deserialize)]
pub(crate) struct CreateContent {
    #[serde(default = "first_room_version")]
    pub(crate) room_version: RoomVersionId,
    #[serde(default)]
    pub(crate) additional_creators: Vec<OwnedUserId>,
    pub(crate) predecessor: Option<Predecessor>,
    #[serde(rename = "type")]
    pub(crate) room_type: Option<RoomType>,
}

fn first_room_version() -> RoomVersionId {
    RoomVersionId::V1
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct Predecessor {
    pub(crate) room_id: OwnedRoomId,
}

pub(crate) fn content<C: DeserializeOwned>(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    event_type: &StateEventType,
    state_key: &str,
) -> Result<Option<C>, StoreError> {
    let Some(row) = tx.state_event(room_id, event_type, state_key)? else {
        return Ok(None);
    };
    Ok(row.raw.get_field("content").ok().flatten())
}

/// The event the user's `m.fully_read` marker names.
pub(crate) fn fully_read(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
) -> Result<Option<OwnedEventId>, StoreError> {
    Ok(tx
        .room_account_data(room_id, &RoomAccountDataEventType::FullyRead)?
        .and_then(|raw| raw.get_field::<FullyReadContent>("content").ok().flatten())
        .map(|content| content.event_id))
}

#[derive(Deserialize)]
struct FullyReadContent {
    event_id: OwnedEventId,
}

fn stripped_content<C: DeserializeOwned>(
    stripped: &[StrippedStateRow],
    event_type: &StateEventType,
    state_key: &str,
) -> Option<C> {
    stripped
        .iter()
        .find(|row| &row.event_type == event_type && row.state_key == state_key)
        .and_then(|row| row.raw.get_field("content").ok().flatten())
}

/// The state a room's row is worked out from.
#[derive(Default)]
pub(crate) struct RoomStateView {
    pub(crate) name: Option<String>,
    pub(crate) canonical_alias: Option<RoomCanonicalAliasEventContent>,
    pub(crate) create: Option<CreateContent>,
    pub(crate) creator: Option<OwnedUserId>,
    pub(crate) tombstone: Option<RoomTombstoneEventContent>,
    pub(crate) service_members: Vec<OwnedUserId>,
}

#[derive(Default, Deserialize)]
struct MemberHints {
    #[serde(default)]
    service_members: Vec<OwnedUserId>,
}

impl RoomStateView {
    pub(crate) fn read(
        tx: &ReadTx<'_>,
        room_id: &RoomId,
        membership: &MembershipState,
    ) -> Result<Self, StoreError> {
        let stripped = if is_stripped(membership) {
            tx.stripped_state(room_id)?
        } else {
            Vec::new()
        };
        let get = |event_type: StateEventType| -> Result<Option<_>, StoreError> {
            match stripped_content(&stripped, &event_type, "") {
                Some(found) => Ok(Some(found)),
                None => content::<serde_json::Value>(tx, room_id, &event_type, ""),
            }
        };
        let name = get(StateEventType::RoomName)?
            .and_then(|value| serde_json::from_value::<RoomNameEventContent>(value).ok())
            .map(|content| content.name)
            .filter(|name| !name.is_empty());
        let canonical_alias = get(StateEventType::RoomCanonicalAlias)?
            .and_then(|value| serde_json::from_value(value).ok());
        let create = get(StateEventType::RoomCreate)?
            .and_then(|value| serde_json::from_value::<CreateContent>(value).ok());
        let tombstone = get(StateEventType::RoomTombstone)?
            .and_then(|value| serde_json::from_value(value).ok());
        let service_members = get(StateEventType::MemberHints)?
            .and_then(|value| serde_json::from_value::<MemberHints>(value).ok())
            .unwrap_or_default()
            .service_members;
        let creator = creator_of(tx, room_id, &stripped)?;
        Ok(Self {
            name,
            canonical_alias,
            create,
            creator,
            tombstone,
            service_members,
        })
    }

    /// Who created the room: since room version 12 they hold power without
    /// the power levels saying so, and can be several.
    pub(crate) fn creators(&self) -> Vec<OwnedUserId> {
        let Some(create) = &self.create else {
            return Vec::new();
        };
        let explicit = rules_of(&create.room_version)
            .authorization
            .explicitly_privilege_room_creators;
        let additional = explicit.then_some(&create.additional_creators);
        self.creator
            .iter()
            .chain(additional.into_iter().flatten())
            .cloned()
            .collect()
    }

    fn power_levels(&self, content: Option<RoomPowerLevelsEventContent>) -> RoomPowerLevels {
        let rules = self
            .create
            .as_ref()
            .map_or(RoomVersionRules::V11, |create| {
                rules_of(&create.room_version)
            });
        let source = content.map_or(RoomPowerLevelsSource::None, RoomPowerLevelsSource::Original);
        RoomPowerLevels::new(source, &rules.authorization, self.creators())
    }

    pub(crate) fn is_space(&self) -> bool {
        self.create
            .as_ref()
            .is_some_and(|create| create.room_type == Some(RoomType::Space))
    }
}

pub(crate) fn is_stripped(membership: &MembershipState) -> bool {
    matches!(membership, MembershipState::Invite | MembershipState::Knock)
}

fn rules_of(room_version: &RoomVersionId) -> RoomVersionRules {
    room_version.rules().unwrap_or(RoomVersionRules::V11)
}

fn creator_of(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    stripped: &[StrippedStateRow],
) -> Result<Option<OwnedUserId>, StoreError> {
    let from_stripped = stripped
        .iter()
        .find(|row| row.event_type == StateEventType::RoomCreate)
        .and_then(|row| row.raw.get_field("sender").ok().flatten());
    if from_stripped.is_some() {
        return Ok(from_stripped);
    }
    Ok(tx
        .state_event(room_id, &StateEventType::RoomCreate, "")?
        .and_then(|row: StateRow| row.raw.get_field("sender").ok().flatten()))
}

/// The room's power levels, or the defaults a room has without any.
pub(crate) fn power_levels(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
) -> Result<RoomPowerLevels, StoreError> {
    let stored = content(tx, room_id, &StateEventType::RoomPowerLevels, "")?;
    power_levels_from(tx, room_id, stored)
}

/// `content` as the power levels of the room: what they mean depends on its
/// version and creators.
pub(crate) fn power_levels_from(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    content: Option<RoomPowerLevelsEventContent>,
) -> Result<RoomPowerLevels, StoreError> {
    let view = RoomStateView::read(tx, room_id, &MembershipState::Join)?;
    Ok(view.power_levels(content))
}

/// [`power_levels`] for a room whose state view was read already.
pub(crate) fn power_levels_in(
    tx: &ReadTx<'_>,
    room_id: &RoomId,
    view: &RoomStateView,
) -> Result<RoomPowerLevels, StoreError> {
    let stored = content(tx, room_id, &StateEventType::RoomPowerLevels, "")?;
    Ok(view.power_levels(stored))
}
