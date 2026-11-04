//! The power level each room action needs, and changing those thresholds as
//! far as the current user's own level allows.

use super::lookup::joined_room;
use crate::client::{
    rooms::members::{
        POWER_LEVEL_WRITES, forbidden, power_level_data, power_levels_of, room_lock,
        server_power_levels,
    },
    rooms::profile::wait_for_state_echo,
    session::lifecycle::{check_issuing_session, current_client},
};
use crate::dto::{PowerLevelActionData, PowerLevelThresholdData, RoomPowerLevelSettingsData};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Room,
    ruma::{
        Int, UserId,
        events::{
            StateEventType, TimelineEventType,
            room::power_levels::{RoomPowerLevels, UserPowerLevel},
        },
    },
};
use serde_json::{Map, Value};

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

pub(in crate::client) fn power_level_settings(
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

pub async fn room_power_level_settings(room_id: &str) -> HubResult<RoomPowerLevelSettingsData> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    Ok(power_level_settings(
        &room.power_levels_or_default().await,
        room.own_user_id(),
    ))
}

pub async fn set_room_power_level_threshold(
    room_id: &str,
    action: PowerLevelActionData,
    level: i64,
) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    change_threshold(&room, action, level).await
}

/// Like member levels, the change is made to the power levels the server
/// holds right now, so neither a change from another client since the last
/// sync nor fields this client does not know are lost; the SDK's
/// `apply_power_level_changes` edits the synced copy through a typed round
/// trip and covers only some of these thresholds.
///
/// Raising `state_default` must not also raise the listed state events that
/// relied on it, so those keep their previous level as their own entry.
pub(in crate::client) async fn change_threshold(
    room: &Room,
    action: PowerLevelActionData,
    level: i64,
) -> HubResult<()> {
    let level = Int::new(level)
        .ok_or_else(|| HubError::invalid(format!("Power level {level} is out of range")))?;
    let write_lock = room_lock(&POWER_LEVEL_WRITES.current(), room.room_id());
    let _write = write_lock.lock().await;
    let mut content = server_power_levels(room).await?;
    let power_levels = power_levels_of(room, &content)?;
    let own_user_id = room.own_user_id();
    let allowed = may_change_threshold(&power_levels, own_user_id, action)
        && UserPowerLevel::Int(level) <= power_levels.for_user(own_user_id);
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
    check_issuing_session()?;
    let mut updates = room.subscribe_to_updates();
    let response = room
        .send_state_event_raw(
            StateEventType::RoomPowerLevels.to_string().as_str(),
            "",
            Value::Object(content),
        )
        .await
        .map_err(|error| HubError::sdk("Failed to change permissions", &error))?;
    wait_for_state_echo(
        room,
        &mut updates,
        StateEventType::RoomPowerLevels,
        &response.event_id,
    )
    .await;
    Ok(())
}

fn set_level(content: &mut Map<String, Value>, location: Location, level: Int) -> HubResult<()> {
    let (map, key) = match location {
        Location::Messages => {
            content.insert("events_default".to_owned(), Value::from(i64::from(level)));
            return Ok(());
        }
        Location::Field(field) => {
            content.insert(field.key().to_owned(), Value::from(i64::from(level)));
            return Ok(());
        }
        Location::Event(event_type) => {
            return set_event_level(content, event_type.to_string(), level);
        }
        Location::RoomNotification => ("notifications", "room".to_owned()),
    };
    insert_nested(content, map, key, level)
}

fn set_event_level(
    content: &mut Map<String, Value>,
    event_type: String,
    level: Int,
) -> HubResult<()> {
    insert_nested(content, "events", event_type, level)
}

fn insert_nested(
    content: &mut Map<String, Value>,
    map: &'static str,
    key: String,
    level: Int,
) -> HubResult<()> {
    let level = Value::from(i64::from(level));
    content
        .entry(map)
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .ok_or_else(|| HubError::invalid(format!("The room's power levels hold no valid {map}")))?
        .insert(key, level);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{change_threshold, power_level_settings};
    use crate::client::testing::homeserver::{
        MODERATION_ROOM_ID, OWN_USER_ID, Requests, Route, StateWrites, moderation_client,
    };
    use crate::dto::{PowerLevelActionData as Action, RoomPowerLevelSettingsData};
    use crate::error::{ErrorCode, HubError};
    use matrix_sdk::{
        Client, Room,
        ruma::{
            UserId,
            events::room::power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent},
            owned_room_id, owned_user_id,
            room_version_rules::AuthorizationRules,
        },
    };
    use serde_json::{Value, json};
    use std::sync::{Arc, Mutex};

    const ADMIN: &str = "@admin:localhost";

    fn power_levels(content: Value, rules: &AuthorizationRules) -> RoomPowerLevels {
        let content = match serde_json::from_value::<RoomPowerLevelsEventContent>(content) {
            Ok(content) => content,
            Err(error) => panic!("invalid power levels: {error}"),
        };
        RoomPowerLevels::new(
            content.into(),
            rules,
            [owned_user_id!("@creator:localhost")],
        )
    }

    fn user(id: &str) -> &UserId {
        match <&UserId>::try_from(id) {
            Ok(user_id) => user_id,
            Err(error) => panic!("invalid user id {id}: {error}"),
        }
    }

    fn level_of(settings: &RoomPowerLevelSettingsData, action: Action) -> (i64, bool) {
        match settings
            .thresholds
            .iter()
            .find(|threshold| threshold.action == action)
        {
            Some(threshold) => (threshold.level, threshold.can_change),
            None => panic!("{action:?} is missing"),
        }
    }

    #[test]
    fn state_events_without_their_own_entry_follow_the_state_default() {
        let levels = power_levels(
            json!({
                "users": { OWN_USER_ID: 50, ADMIN: 100 },
                "state_default": 75,
                "events": { "m.room.name": 50, "m.room.power_levels": 50 },
                "notifications": { "room": 20 },
            }),
            &AuthorizationRules::V10,
        );
        let settings = power_level_settings(&levels, user(OWN_USER_ID));
        assert!(settings.can_change);
        assert_eq!(settings.own_level, Some(50));
        assert_eq!(level_of(&settings, Action::ChangeName), (50, true));
        assert_eq!(
            level_of(&settings, Action::ChangeTopic),
            (75, true),
            "an inherited level is not replaced, so only the new value has to be within reach"
        );
        assert_eq!(
            level_of(&settings, Action::ChangeOtherSettings),
            (75, false)
        );
        assert_eq!(level_of(&settings, Action::NotifyRoom), (20, true));
        assert_eq!(level_of(&settings, Action::SendMessages), (0, true));
        assert_eq!(level_of(&settings, Action::Ban), (50, true));

        let member = power_level_settings(&levels, user("@member:localhost"));
        assert!(!member.can_change);
        assert!(
            member
                .thresholds
                .iter()
                .all(|threshold| !threshold.can_change)
        );
    }

    #[test]
    fn message_overrides_decide_the_level_for_sending_messages() {
        let levels = power_levels(
            json!({
                "users": { OWN_USER_ID: 50 },
                "events_default": 0,
                "events": { "m.room.power_levels": 50, "m.room.encrypted": 100 },
            }),
            &AuthorizationRules::V10,
        );
        let settings = power_level_settings(&levels, user(OWN_USER_ID));
        assert_eq!(level_of(&settings, Action::SendMessages), (100, false));
    }

    #[test]
    fn creators_of_v12_rooms_may_change_every_threshold() {
        let levels = power_levels(
            json!({ "events": { "m.room.power_levels": 100 } }),
            &AuthorizationRules::V12,
        );
        let settings = power_level_settings(&levels, user("@creator:localhost"));
        assert_eq!(settings.own_level, None);
        assert!(
            settings
                .thresholds
                .iter()
                .all(|threshold| threshold.can_change)
        );
    }

    fn power_levels_event(content: Value) -> Value {
        json!({
            "type": "m.room.power_levels",
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": "$power",
            "origin_server_ts": 3,
            "content": content,
        })
    }

    fn content(own_level: i64) -> Value {
        json!({
            "users": { OWN_USER_ID: own_level, ADMIN: 100 },
            "events": { "m.room.power_levels": 50, "m.room.name": 50 },
            "notifications": { "room": 50, "org.example.mention": 10 },
            "org.example.custom": { "kept": true },
        })
    }

    async fn room_with(server_content: Value) -> (Client, Room, Requests) {
        let server = Arc::new(Mutex::new(server_content.clone()));
        let (client, requests) = moderation_client(
            vec![power_levels_event(server_content)],
            StateWrites::Accept,
            move |line| {
                (line.starts_with("GET") && line.contains("/state/m.room.power_levels")).then(
                    || {
                        Route::ok(
                            server
                                .lock()
                                .unwrap_or_else(|poisoned| poisoned.into_inner())
                                .clone(),
                        )
                    },
                )
            },
        )
        .await;
        let Some(room) = client.get_room(&owned_room_id!("!moderation:localhost")) else {
            panic!("{MODERATION_ROOM_ID} was not synced");
        };
        (client, room, requests)
    }

    fn written(requests: &Requests) -> Value {
        match requests.json_body("/state/m.room.power_levels") {
            Some(body) => body,
            None => panic!("no power levels were written"),
        }
    }

    fn expect_error<T>(result: Result<T, HubError>) -> HubError {
        match result {
            Ok(_) => panic!("the change should have failed"),
            Err(error) => error,
        }
    }

    #[tokio::test]
    async fn a_threshold_change_rewrites_only_its_own_entry() -> Result<(), HubError> {
        let (_client, room, requests) = room_with(content(100)).await;

        change_threshold(&room, Action::ChangeTopic, 100).await?;
        let mut expected = content(100);
        expected["events"]["m.room.topic"] = json!(100);
        assert_eq!(written(&requests), expected);

        change_threshold(&room, Action::NotifyRoom, 0).await?;
        let mut expected = content(100);
        expected["notifications"]["room"] = json!(0);
        assert_eq!(
            written(&requests),
            expected,
            "each change starts from the server's content, unknown keys included"
        );

        change_threshold(&room, Action::SendMessages, 50).await?;
        assert_eq!(written(&requests).get("events_default"), Some(&json!(50)));
        Ok(())
    }

    #[tokio::test]
    async fn sending_messages_also_moves_existing_message_overrides() -> Result<(), HubError> {
        let mut server_content = content(100);
        server_content["events"]["m.room.message"] = json!(0);
        let (_client, room, requests) = room_with(server_content.clone()).await;

        change_threshold(&room, Action::SendMessages, 100).await?;
        let mut expected = server_content;
        expected["events_default"] = json!(100);
        expected["events"]["m.room.message"] = json!(100);
        assert_eq!(
            written(&requests),
            expected,
            "no m.room.encrypted entry is added where none existed"
        );
        Ok(())
    }

    #[tokio::test]
    async fn the_state_default_change_keeps_the_listed_state_events_where_they_were()
    -> Result<(), HubError> {
        let (_client, room, requests) = room_with(content(100)).await;
        change_threshold(&room, Action::ChangeOtherSettings, 100).await?;
        let body = written(&requests);
        assert_eq!(body["state_default"], json!(100));
        assert_eq!(
            body["events"],
            json!({
                "m.room.power_levels": 50,
                "m.room.name": 50,
                "m.room.topic": 50,
                "m.room.avatar": 50,
                "m.room.join_rules": 50,
                "m.room.history_visibility": 50,
                "m.room.encryption": 50,
                "m.room.pinned_events": 50,
            })
        );
        Ok(())
    }

    #[tokio::test]
    async fn thresholds_beyond_the_own_level_are_refused_before_any_request() {
        let mut server_content = content(50);
        server_content["ban"] = json!(75);
        let (_client, room, requests) = room_with(server_content).await;

        let error = expect_error(change_threshold(&room, Action::Invite, 75).await);
        assert_eq!(error.code, ErrorCode::Forbidden, "above the own level");
        let error = expect_error(change_threshold(&room, Action::Ban, 50).await);
        assert_eq!(error.code, ErrorCode::Forbidden, "currently above it");
        let error = expect_error(change_threshold(&room, Action::Kick, i64::MAX).await);
        assert_eq!(error.code, ErrorCode::Invalid);
        assert!(requests.json_body("/state/m.room.power_levels").is_none());
    }
}
