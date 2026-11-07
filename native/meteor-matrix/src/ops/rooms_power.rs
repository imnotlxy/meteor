//! Changing power levels: a member's, and the level each room action needs,
//! as far as the user's own level allows.
//!
//! A change is made to the power levels the server holds right now, edited as
//! raw JSON: the synced copy may miss another client's latest change, and a
//! typed round trip would drop fields this client does not know. Changes from
//! this client take turns per room so that neither overwrites the other.

use super::rooms_members::{forbidden, may_change_power_level, power_level_data};
use super::support::{joined_room, own_user, parse_user, send_state, session_of, store_failure};
use crate::accounts::Account;
use crate::runtime::Session;
use meteor_dto::{
    ErrorCode, HubError, PowerLevelActionData, PowerLevelThresholdData, RoomPowerLevelSettingsData,
};
use ruma::{
    Int, RoomId, UserId,
    api::client::state::get_state_event_for_key,
    events::{
        StateEventType, TimelineEventType,
        room::power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent, UserPowerLevel},
    },
};
use serde_json::{Map, Value};
use std::sync::Arc;

/// In the order the page lists them.
const ACTIONS: [PowerLevelActionData; 15] = [
    PowerLevelActionData::SendMessages,
    PowerLevelActionData::RedactOthers,
    PowerLevelActionData::PinMessages,
    PowerLevelActionData::NotifyRoom,
    PowerLevelActionData::Invite,
    PowerLevelActionData::Kick,
    PowerLevelActionData::Ban,
    PowerLevelActionData::ChangeName,
    PowerLevelActionData::ChangeTopic,
    PowerLevelActionData::ChangeAvatar,
    PowerLevelActionData::ChangeJoinRule,
    PowerLevelActionData::ChangeHistoryVisibility,
    PowerLevelActionData::EnableEncryption,
    PowerLevelActionData::ChangePowerLevels,
    PowerLevelActionData::ChangeOtherSettings,
];

/// Where a threshold lives in the `m.room.power_levels` content.
enum Location {
    /// `events_default` together with the message event types that may
    /// override it, so the level shown is the one members actually face.
    Messages,
    Field(Field),
    Event(StateEventType),
    RoomNotification,
}

#[derive(Clone, Copy)]
enum Field {
    Invite,
    Kick,
    Ban,
    Redact,
    StateDefault,
}

impl Field {
    fn key(self) -> &'static str {
        match self {
            Self::Invite => "invite",
            Self::Kick => "kick",
            Self::Ban => "ban",
            Self::Redact => "redact",
            Self::StateDefault => "state_default",
        }
    }

    fn level(self, power_levels: &RoomPowerLevels) -> Int {
        match self {
            Self::Invite => power_levels.invite,
            Self::Kick => power_levels.kick,
            Self::Ban => power_levels.ban,
            Self::Redact => power_levels.redact,
            Self::StateDefault => power_levels.state_default,
        }
    }
}

fn location(action: PowerLevelActionData) -> Location {
    use PowerLevelActionData as Action;
    match action {
        Action::SendMessages => Location::Messages,
        Action::Invite => Location::Field(Field::Invite),
        Action::Kick => Location::Field(Field::Kick),
        Action::Ban => Location::Field(Field::Ban),
        Action::RedactOthers => Location::Field(Field::Redact),
        Action::ChangeOtherSettings => Location::Field(Field::StateDefault),
        Action::NotifyRoom => Location::RoomNotification,
        Action::PinMessages => Location::Event(StateEventType::RoomPinnedEvents),
        Action::ChangeName => Location::Event(StateEventType::RoomName),
        Action::ChangeTopic => Location::Event(StateEventType::RoomTopic),
        Action::ChangeAvatar => Location::Event(StateEventType::RoomAvatar),
        Action::ChangeJoinRule => Location::Event(StateEventType::RoomJoinRules),
        Action::ChangeHistoryVisibility => Location::Event(StateEventType::RoomHistoryVisibility),
        Action::EnableEncryption => Location::Event(StateEventType::RoomEncryption),
        Action::ChangePowerLevels => Location::Event(StateEventType::RoomPowerLevels),
    }
}

/// Event types whose own entry overrides `events_default` for sending
/// messages; an encrypted room's messages are all `m.room.encrypted`.
const MESSAGE_EVENT_TYPES: [TimelineEventType; 2] = [
    TimelineEventType::RoomMessage,
    TimelineEventType::RoomEncrypted,
];

/// The level in force for `action`: a state event without its own entry
/// falls back to `state_default`, a message type to `events_default`.
fn threshold(power_levels: &RoomPowerLevels, action: PowerLevelActionData) -> Int {
    match location(action) {
        Location::Messages => MESSAGE_EVENT_TYPES
            .iter()
            .map(|event_type| {
                power_levels
                    .events
                    .get(event_type)
                    .copied()
                    .unwrap_or(power_levels.events_default)
            })
            .max()
            .unwrap_or(power_levels.events_default),
        Location::Field(field) => field.level(power_levels),
        Location::RoomNotification => power_levels.notifications.room,
        Location::Event(event_type) => {
            explicit_event_level(power_levels, event_type).unwrap_or(power_levels.state_default)
        }
    }
}

fn explicit_event_level(power_levels: &RoomPowerLevels, event_type: StateEventType) -> Option<Int> {
    power_levels
        .events
        .get(&TimelineEventType::from(event_type))
        .copied()
}

/// The values a change of `action` overwrites. An event type without its
/// own entry only inherits its level, so changing it adds an entry and has
/// no old value the homeserver compares against.
fn replaced_levels(power_levels: &RoomPowerLevels, action: PowerLevelActionData) -> Vec<Int> {
    match location(action) {
        Location::Messages => std::iter::once(power_levels.events_default)
            .chain(
                MESSAGE_EVENT_TYPES
                    .iter()
                    .filter_map(|event_type| power_levels.events.get(event_type).copied()),
            )
            .collect(),
        Location::Field(field) => vec![field.level(power_levels)],
        Location::RoomNotification => vec![power_levels.notifications.room],
        Location::Event(event_type) => explicit_event_level(power_levels, event_type)
            .into_iter()
            .collect(),
    }
}

/// The homeserver only accepts a threshold change from a user whose level
/// reaches both every replaced value and the new one.
fn may_change_threshold(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
    action: PowerLevelActionData,
) -> bool {
    let own_level = power_levels.for_user(own_user_id);
    power_levels.user_can_send_state(own_user_id, StateEventType::RoomPowerLevels)
        && replaced_levels(power_levels, action)
            .into_iter()
            .all(|level| UserPowerLevel::Int(level) <= own_level)
}

fn power_level_settings(
    power_levels: &RoomPowerLevels,
    own_user_id: &UserId,
) -> RoomPowerLevelSettingsData {
    RoomPowerLevelSettingsData {
        thresholds: ACTIONS
            .iter()
            .map(|&action| PowerLevelThresholdData {
                action,
                level: threshold(power_levels, action).into(),
                can_change: may_change_threshold(power_levels, own_user_id, action),
            })
            .collect(),
        own_level: power_level_data(power_levels.for_user(own_user_id)),
        can_change: power_levels.user_can_send_state(own_user_id, StateEventType::RoomPowerLevels),
        users_default: power_levels.users_default.into(),
    }
}

pub async fn room_power_level_settings(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<RoomPowerLevelSettingsData, HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let power_levels = session
        .rooms
        .power_levels(&room_id)
        .await
        .map_err(store_failure)?;
    Ok(power_level_settings(&power_levels, &own_user(&session)?))
}

/// The power levels the server holds, as they are and as they govern. A room
/// without any is governed by the defaults, which the first change writes out.
async fn server_power_levels(
    session: &Session,
    room_id: &RoomId,
) -> Result<(Map<String, Value>, RoomPowerLevels), HubError> {
    let request = get_state_event_for_key::v3::Request::new(
        room_id.to_owned(),
        StateEventType::RoomPowerLevels,
        String::new(),
    );
    let content = match session.send_until_answered(request).await {
        Ok(response) => serde_json::from_str(response.event_or_content.get()).map_err(invalid)?,
        Err(error) if error.code() == ErrorCode::NotFound => {
            let defaults = session
                .rooms
                .power_levels(room_id)
                .await
                .map_err(store_failure)?;
            let defaults = RoomPowerLevelsEventContent::try_from(defaults).map_err(invalid)?;
            serde_json::to_value(defaults).map_err(invalid)?
        }
        Err(error) => return Err(error.to_hub("Failed to load power levels")),
    };
    let Value::Object(content) = content else {
        return Err(HubError::invalid(
            "The room's power levels are not an object",
        ));
    };
    let typed = serde_json::from_value(Value::Object(content.clone())).map_err(invalid)?;
    let governing = session
        .rooms
        .power_levels_from(room_id, typed)
        .await
        .map_err(store_failure)?;
    Ok((content, governing))
}

fn invalid(error: impl std::fmt::Display) -> HubError {
    HubError::invalid(format!("Invalid power levels: {error}"))
}

fn level_in_range(level: i64) -> Result<Int, HubError> {
    Int::new(level).ok_or_else(|| HubError::invalid(format!("Power level {level} is out of range")))
}

async fn send_power_levels(
    session: &Session,
    room_id: &RoomId,
    content: Map<String, Value>,
    failure: &str,
) -> Result<(), HubError> {
    let event_type = StateEventType::RoomPowerLevels;
    send_state(session, room_id, event_type, "", Value::Object(content))
        .await
        .map_err(|error| error.to_hub(failure))?;
    Ok(())
}

/// Lowering one's own level is allowed like any other change, though nothing
/// but someone else with a higher level can raise it back.
pub async fn set_room_member_power_level(
    account: &Arc<Account>,
    room_id: &str,
    user_id: &str,
    power_level: i64,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let user_id = parse_user(user_id)?;
    let level = level_in_range(power_level)?;
    let turn = session.power_level_writes.of(&*room_id);
    let _turn = turn.lock().await;
    let (mut content, power_levels) = server_power_levels(&session, &room_id).await?;
    let own_user_id = own_user(&session)?;
    let allowed = may_change_power_level(&power_levels, &own_user_id, &user_id)
        && UserPowerLevel::Int(level) <= power_levels.for_user(&own_user_id);
    if !allowed {
        return Err(forbidden(&format!(
            "set the power level of {user_id} to {power_level}"
        )));
    }
    let users = content
        .entry("users")
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(|| HubError::invalid("The room's power levels list no users"))?;
    if level == power_levels.users_default {
        users.remove(user_id.as_str());
    } else {
        users.insert(user_id.to_string(), Value::from(i64::from(level)));
    }
    send_power_levels(&session, &room_id, content, "Failed to change power level").await
}

/// Raising `state_default` must not also raise the listed state events that
/// relied on it, so those keep their previous level as their own entry.
pub async fn set_room_power_level_threshold(
    account: &Arc<Account>,
    room_id: &str,
    action: PowerLevelActionData,
    level: i64,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let level = level_in_range(level)?;
    let turn = session.power_level_writes.of(&*room_id);
    let _turn = turn.lock().await;
    let (mut content, power_levels) = server_power_levels(&session, &room_id).await?;
    let own_user_id = own_user(&session)?;
    let allowed = may_change_threshold(&power_levels, &own_user_id, action)
        && UserPowerLevel::Int(level) <= power_levels.for_user(&own_user_id);
    if !allowed {
        return Err(forbidden(&format!(
            "require power level {level} for {action:?}"
        )));
    }
    if matches!(action, PowerLevelActionData::ChangeOtherSettings) {
        for other in ACTIONS {
            if let Location::Event(event_type) = location(other)
                && explicit_event_level(&power_levels, event_type.clone()).is_none()
            {
                set_level(
                    &mut content,
                    Location::Event(event_type),
                    power_levels.state_default,
                )?;
            }
        }
    }
    if matches!(action, PowerLevelActionData::SendMessages) {
        for event_type in &MESSAGE_EVENT_TYPES {
            if power_levels.events.contains_key(event_type) {
                set_event_level(&mut content, event_type.to_string(), level)?;
            }
        }
    }
    set_level(&mut content, location(action), level)?;
    send_power_levels(&session, &room_id, content, "Failed to change permissions").await
}

fn set_level(
    content: &mut Map<String, Value>,
    location: Location,
    level: Int,
) -> Result<(), HubError> {
    match location {
        Location::Messages => {
            content.insert("events_default".to_owned(), Value::from(i64::from(level)));
            Ok(())
        }
        Location::Field(field) => {
            content.insert(field.key().to_owned(), Value::from(i64::from(level)));
            Ok(())
        }
        Location::Event(event_type) => set_event_level(content, event_type.to_string(), level),
        Location::RoomNotification => {
            insert_nested(content, "notifications", "room".to_owned(), level)
        }
    }
}

fn set_event_level(
    content: &mut Map<String, Value>,
    event_type: String,
    level: Int,
) -> Result<(), HubError> {
    insert_nested(content, "events", event_type, level)
}

fn insert_nested(
    content: &mut Map<String, Value>,
    map: &'static str,
    key: String,
    level: Int,
) -> Result<(), HubError> {
    let level = Value::from(i64::from(level));
    content
        .entry(map)
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(|| HubError::invalid(format!("The room's power levels hold no valid {map}")))?
        .insert(key, level);
    Ok(())
}
