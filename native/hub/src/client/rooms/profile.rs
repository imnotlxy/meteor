//! Editing a room's name, topic and avatar, and which of them the current
//! user's power level allows changing.

use super::lookup::joined_room;
use crate::client::session::registry;
use crate::client::{rooms::creation::avatar_mime, session::lifecycle::current_client};
use crate::dto::RoomProfilePermissionsData;
use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::sync::{RoomUpdates, State};
use matrix_sdk::{
    Room,
    deserialized_responses::RawAnySyncOrStrippedState,
    ruma::{
        OwnedEventId, OwnedRoomId, UserId,
        events::{
            AnySyncTimelineEvent, StateEventType,
            room::{
                avatar::{ImageInfo, RoomAvatarEventContent},
                name::RoomNameEventContent,
                power_levels::RoomPowerLevels,
                topic::RoomTopicEventContent,
            },
        },
        serde::Raw,
    },
};
use tokio::{sync::broadcast::error::RecvError, time::Duration};

/// How long a successful change waits for sync to deliver it back, so that
/// reloading the room afterwards already shows it.
const STATE_ECHO_TIMEOUT: Duration = if cfg!(test) {
    Duration::from_millis(100)
} else {
    Duration::from_secs(10)
};

pub(in crate::client) fn room_profile_permissions(
    power_levels: &RoomPowerLevels,
    user_id: &UserId,
) -> RoomProfilePermissionsData {
    RoomProfilePermissionsData {
        can_edit_name: power_levels.user_can_send_state(user_id, StateEventType::RoomName),
        can_edit_topic: power_levels.user_can_send_state(user_id, StateEventType::RoomTopic),
        can_edit_avatar: power_levels.user_can_send_state(user_id, StateEventType::RoomAvatar),
    }
}

/// Rooms without a power levels event fall back to the spec defaults, which
/// still give the creators full control.
pub(in crate::client) async fn own_room_profile_permissions(
    room: &Room,
) -> RoomProfilePermissionsData {
    room_profile_permissions(&room.power_levels_or_default().await, room.own_user_id())
}

/// Tells an open room details page to reload whenever sync changes the state
/// of its room: the profile, the member count, or the power levels that
/// decide what may be edited.
pub(in crate::client) fn emit_room_details_changes(updates: &RoomUpdates) {
    for room_id in rooms_with_state_changes(updates) {
        crate::ffi::events::room_details_changed(&registry::running(), room_id.as_str());
    }
}

fn rooms_with_state_changes(updates: &RoomUpdates) -> Vec<&OwnedRoomId> {
    updates
        .joined
        .iter()
        .filter(|(_, update)| {
            let (State::Before(state) | State::After(state)) = &update.state;
            !state.is_empty()
                || update
                    .timeline
                    .events
                    .iter()
                    .any(|event| may_change_room_state(event.raw()))
        })
        .map(|(room_id, _)| room_id)
        .collect()
}

/// A redaction carries no state key, yet redacting the current name, topic or
/// avatar clears it. Telling which event a redaction targets would mean a
/// store lookup per sync, so every redaction counts: a needless reload of an
/// open details page is cheap.
fn may_change_room_state(event: &Raw<AnySyncTimelineEvent>) -> bool {
    event
        .get_field::<String>("state_key")
        .ok()
        .flatten()
        .is_some()
        || event
            .get_field::<String>("type")
            .ok()
            .flatten()
            .is_some_and(|event_type| event_type == "m.room.redaction")
}

pub async fn set_room_name(room_id: &str, name: String) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    rename_room(&room, name).await
}

pub async fn set_room_topic(room_id: &str, topic: Option<String>) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    change_room_topic(&room, topic).await
}

pub async fn set_room_avatar(
    room_id: &str,
    content_type: Option<String>,
    data: Vec<u8>,
) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    change_room_avatar(&room, content_type, data).await
}

pub async fn remove_room_avatar(room_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    clear_room_avatar(&room).await
}

/// An empty name removes the room's own name, so clients fall back to one
/// computed from its members, as Element does.
pub(in crate::client) async fn rename_room(room: &Room, name: String) -> HubResult<()> {
    let name = name.trim();
    ensure_can_send_state(room, StateEventType::RoomName).await?;
    let mut updates = room.subscribe_to_updates();
    let response = room
        .send_state_event(RoomNameEventContent::new(name.to_owned()))
        .await
        .map_err(|error| HubError::sdk("Failed to rename room", &error))?;
    wait_for_state_echo(
        room,
        &mut updates,
        StateEventType::RoomName,
        &response.event_id,
    )
    .await;
    Ok(())
}

/// An empty topic is how the spec removes one.
pub(in crate::client) async fn change_room_topic(
    room: &Room,
    topic: Option<String>,
) -> HubResult<()> {
    let topic = topic.as_deref().map(str::trim).unwrap_or_default();
    ensure_can_send_state(room, StateEventType::RoomTopic).await?;
    let mut updates = room.subscribe_to_updates();
    let response = room
        .send_state_event(RoomTopicEventContent::new(topic.to_owned()))
        .await
        .map_err(|error| HubError::sdk("Failed to change room topic", &error))?;
    wait_for_state_echo(
        room,
        &mut updates,
        StateEventType::RoomTopic,
        &response.event_id,
    )
    .await;
    Ok(())
}

pub(in crate::client) async fn change_room_avatar(
    room: &Room,
    content_type: Option<String>,
    data: Vec<u8>,
) -> HubResult<()> {
    if data.is_empty() {
        return Err(HubError::invalid("Selected avatar is empty"));
    }
    let content_type = avatar_mime(content_type.as_deref())?;
    // Checked before uploading, so a refused change leaves no orphaned media.
    ensure_can_send_state(room, StateEventType::RoomAvatar).await?;
    let mut info = ImageInfo::new();
    info.size = u32::try_from(data.len()).ok().map(Into::into);
    let mut updates = room.subscribe_to_updates();
    let response = room
        .upload_avatar(&content_type, data, Some(info))
        .await
        .map_err(|error| HubError::sdk("Failed to change room avatar", &error))?;
    wait_for_state_echo(
        room,
        &mut updates,
        StateEventType::RoomAvatar,
        &response.event_id,
    )
    .await;
    Ok(())
}

pub(in crate::client) async fn clear_room_avatar(room: &Room) -> HubResult<()> {
    ensure_can_send_state(room, StateEventType::RoomAvatar).await?;
    let mut updates = room.subscribe_to_updates();
    let response = room
        .send_state_event(RoomAvatarEventContent::new())
        .await
        .map_err(|error| HubError::sdk("Failed to remove room avatar", &error))?;
    wait_for_state_echo(
        room,
        &mut updates,
        StateEventType::RoomAvatar,
        &response.event_id,
    )
    .await;
    Ok(())
}

pub(in crate::client) async fn ensure_can_send_state(
    room: &Room,
    event_type: StateEventType,
) -> HubResult<()> {
    let power_levels = room.power_levels_or_default().await;
    if power_levels.user_can_send_state(room.own_user_id(), event_type.clone()) {
        Ok(())
    } else {
        Err(HubError::new(
            ErrorCode::Forbidden,
            format!("Your power level does not allow sending {event_type} in this room"),
        ))
    }
}

/// The server accepted the change, but the room only shows it once sync
/// delivers the event; if sync is slow the change still shows up later.
pub(in crate::client) async fn wait_for_state_echo(
    room: &Room,
    updates: &mut tokio::sync::broadcast::Receiver<matrix_sdk::sync::RoomUpdate>,
    event_type: StateEventType,
    event_id: &OwnedEventId,
) {
    wait_for_state(room, updates, event_type, |current| {
        current == Some(event_id)
    })
    .await;
}

/// Like [`wait_for_state_echo`], for SDK calls that do not tell which event
/// they sent: waits until the state no longer is the `previous` event.
pub(in crate::client) async fn wait_for_replaced_state(
    room: &Room,
    updates: &mut tokio::sync::broadcast::Receiver<matrix_sdk::sync::RoomUpdate>,
    event_type: StateEventType,
    previous: Option<&OwnedEventId>,
) {
    wait_for_state(room, updates, event_type, |current| current != previous).await;
}

async fn wait_for_state(
    room: &Room,
    updates: &mut tokio::sync::broadcast::Receiver<matrix_sdk::sync::RoomUpdate>,
    event_type: StateEventType,
    arrived: impl Fn(Option<&OwnedEventId>) -> bool,
) {
    let _ = tokio::time::timeout(STATE_ECHO_TIMEOUT, async {
        while !arrived(
            current_state_event_id(room, event_type.clone())
                .await
                .as_ref(),
        ) {
            if let Err(RecvError::Closed) = updates.recv().await {
                break;
            }
        }
    })
    .await;
}

pub(in crate::client) async fn current_state_event_id(
    room: &Room,
    event_type: StateEventType,
) -> Option<OwnedEventId> {
    match room.get_state_event(event_type, "").await.ok()?? {
        RawAnySyncOrStrippedState::Sync(raw) => raw.get_field("event_id").ok().flatten(),
        RawAnySyncOrStrippedState::Stripped(_) => None,
    }
}

#[cfg(test)]
mod tests {
    use super::{
        change_room_avatar, change_room_topic, clear_room_avatar, own_room_profile_permissions,
        rename_room, room_profile_permissions, rooms_with_state_changes,
    };
    use crate::client::testing::homeserver::{
        OWN_USER_ID, PROFILE_ROOM_ID, Requests, StateWrites, profile_client,
    };
    use crate::dto::RoomProfilePermissionsData;
    use crate::error::{ErrorCode, HubError};
    use matrix_sdk::{
        Client, Room,
        deserialized_responses::TimelineEvent,
        ruma::{
            events::{
                AnySyncTimelineEvent,
                room::power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent},
            },
            owned_room_id, owned_user_id,
            room_version_rules::AuthorizationRules,
            serde::Raw,
        },
        sync::{JoinedRoomUpdate, RoomUpdates, State},
    };
    use serde_json::{Value, json};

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

    fn permissions(name: bool, topic: bool, avatar: bool) -> RoomProfilePermissionsData {
        RoomProfilePermissionsData {
            can_edit_name: name,
            can_edit_topic: topic,
            can_edit_avatar: avatar,
        }
    }

    #[test]
    fn permissions_follow_each_state_event_level() {
        let user = owned_user_id!("@user:localhost");
        let rules = AuthorizationRules::V10;

        let member = power_levels(json!({ "users": { "@user:localhost": 0 } }), &rules);
        assert_eq!(
            room_profile_permissions(&member, &user),
            permissions(false, false, false)
        );

        let moderator = power_levels(json!({ "users": { "@user:localhost": 50 } }), &rules);
        assert_eq!(
            room_profile_permissions(&moderator, &user),
            permissions(true, true, true)
        );

        let topic_for_everyone = power_levels(
            json!({
                "users": { "@user:localhost": 10 },
                "events": { "m.room.topic": 0, "m.room.avatar": 10, "m.room.name": 100 },
            }),
            &rules,
        );
        assert_eq!(
            room_profile_permissions(&topic_for_everyone, &user),
            permissions(false, true, true)
        );

        let raised_default =
            power_levels(json!({ "users_default": 20, "state_default": 20 }), &rules);
        assert_eq!(
            room_profile_permissions(&raised_default, &user),
            permissions(true, true, true)
        );
    }

    #[test]
    fn creators_of_v12_rooms_may_edit_everything() {
        let creator = owned_user_id!("@creator:localhost");
        let levels = power_levels(
            json!({ "events": { "m.room.name": 100, "m.room.topic": 100, "m.room.avatar": 100 } }),
            &AuthorizationRules::V12,
        );
        assert_eq!(
            room_profile_permissions(&levels, &creator),
            permissions(true, true, true)
        );
    }

    #[test]
    fn only_rooms_whose_state_changed_need_reloading() {
        let state_event = json!({
            "type": "m.room.name",
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": "$name",
            "origin_server_ts": 1,
            "content": { "name": "Renamed" },
        });
        let raw_state = match serde_json::from_value::<Raw<_>>(state_event) {
            Ok(raw) => raw,
            Err(error) => panic!("invalid event: {error}"),
        };
        let mut updates = RoomUpdates::default();
        let renamed = JoinedRoomUpdate {
            state: State::After(vec![raw_state]),
            ..Default::default()
        };
        updates
            .joined
            .insert(owned_room_id!("!renamed:localhost"), renamed);
        updates.joined.insert(
            owned_room_id!("!quiet:localhost"),
            JoinedRoomUpdate::default(),
        );

        let changed = rooms_with_state_changes(&updates);
        assert_eq!(changed, [&owned_room_id!("!renamed:localhost")]);
    }

    #[test]
    fn a_redaction_alone_reloads_its_room() {
        let redaction = json!({
            "type": "m.room.redaction",
            "sender": OWN_USER_ID,
            "event_id": "$redaction",
            "origin_server_ts": 2,
            "redacts": "$topic",
            "content": { "redacts": "$topic" },
        });
        let message = json!({
            "type": "m.room.message",
            "sender": OWN_USER_ID,
            "event_id": "$message",
            "origin_server_ts": 2,
            "content": { "msgtype": "m.text", "body": "hi" },
        });
        let mut updates = RoomUpdates::default();
        updates.joined.insert(
            owned_room_id!("!redacted:localhost"),
            joined_update_with_timeline(redaction),
        );
        updates.joined.insert(
            owned_room_id!("!chatty:localhost"),
            joined_update_with_timeline(message),
        );

        let changed = rooms_with_state_changes(&updates);
        assert_eq!(changed, [&owned_room_id!("!redacted:localhost")]);
    }

    fn joined_update_with_timeline(event: Value) -> JoinedRoomUpdate {
        let raw = match serde_json::from_value::<Raw<AnySyncTimelineEvent>>(event) {
            Ok(raw) => raw,
            Err(error) => panic!("invalid event: {error}"),
        };
        let mut update = JoinedRoomUpdate::default();
        update.timeline.events = vec![TimelineEvent::from_plaintext(raw)];
        update
    }

    fn power_levels_event(own_level: i64) -> Value {
        json!({
            "type": "m.room.power_levels",
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": "$power",
            "origin_server_ts": 3,
            "content": {
                "users": { OWN_USER_ID: own_level },
                "events": { "m.room.topic": 0 },
            },
        })
    }

    async fn profile_room(own_level: i64, state_writes: StateWrites) -> (Client, Room, Requests) {
        let (client, requests) =
            profile_client(vec![power_levels_event(own_level)], state_writes).await;
        let Some(room) = client.get_room(&owned_room_id!("!profile:localhost")) else {
            panic!("{PROFILE_ROOM_ID} was not synced");
        };
        (client, room, requests)
    }

    /// Requests about the room or its media, leaving out the encryption
    /// setup a fresh client does on its own.
    fn profile_requests(requests: &Requests) -> Vec<String> {
        requests
            .beyond_sync()
            .into_iter()
            .filter(|line| line.contains("/rooms/") || line.contains("/media/"))
            .collect()
    }

    fn expect_error<T>(result: Result<T, HubError>) -> HubError {
        match result {
            Ok(_) => panic!("the change should have failed"),
            Err(error) => error,
        }
    }

    #[tokio::test]
    async fn synced_power_levels_decide_the_own_permissions() {
        let (_client, room, _) = profile_room(0, StateWrites::Accept).await;
        assert_eq!(
            own_room_profile_permissions(&room).await,
            permissions(false, true, false)
        );

        let (_client, room, _) = profile_room(100, StateWrites::Accept).await;
        assert_eq!(
            own_room_profile_permissions(&room).await,
            permissions(true, true, true)
        );
    }

    #[tokio::test]
    async fn renaming_sends_the_trimmed_name() -> Result<(), HubError> {
        let (_client, room, requests) = profile_room(100, StateWrites::Accept).await;
        rename_room(&room, "  Planning  ".to_owned()).await?;
        assert_eq!(
            requests.json_body("/state/m.room.name"),
            Some(json!({ "name": "Planning" }))
        );
        Ok(())
    }

    #[tokio::test]
    async fn an_empty_name_clears_the_room_name() -> Result<(), HubError> {
        let (_client, room, requests) = profile_room(100, StateWrites::Accept).await;
        rename_room(&room, "   ".to_owned()).await?;
        assert_eq!(
            requests.json_body("/state/m.room.name"),
            Some(json!({ "name": "" }))
        );
        Ok(())
    }

    #[tokio::test]
    async fn a_cleared_name_falls_back_to_the_members() {
        let cleared_name = json!({
            "type": "m.room.name",
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": "$name",
            "origin_server_ts": 3,
            "content": { "name": "" },
        });
        let other_member = json!({
            "type": "m.room.member",
            "state_key": "@bob:localhost",
            "sender": "@bob:localhost",
            "event_id": "$bob",
            "origin_server_ts": 4,
            "content": { "membership": "join", "displayname": "Bob" },
        });
        let (client, _) =
            profile_client(vec![cleared_name, other_member], StateWrites::Accept).await;
        let Some(room) = client.get_room(&owned_room_id!("!profile:localhost")) else {
            panic!("{PROFILE_ROOM_ID} was not synced");
        };

        assert_eq!(room.name(), None);
        let display_name = match room.display_name().await {
            Ok(name) => name.to_string(),
            Err(error) => panic!("computing the display name failed: {error:?}"),
        };
        assert_eq!(display_name, "Bob");
    }

    #[tokio::test]
    async fn topics_are_set_and_cleared() -> Result<(), HubError> {
        let (_client, room, requests) = profile_room(0, StateWrites::Accept).await;
        change_room_topic(&room, Some(" Weekly sync ".to_owned())).await?;
        let topic = requests.json_body("/state/m.room.topic");
        assert_eq!(
            topic.as_ref().and_then(|body| body.get("topic")),
            Some(&json!("Weekly sync"))
        );

        change_room_topic(&room, None).await?;
        let topic = requests.json_body("/state/m.room.topic");
        assert_eq!(
            topic.as_ref().and_then(|body| body.get("topic")),
            Some(&json!(""))
        );
        Ok(())
    }

    #[tokio::test]
    async fn avatars_are_uploaded_then_set_and_removed() -> Result<(), HubError> {
        let (_client, room, requests) = profile_room(100, StateWrites::Accept).await;
        change_room_avatar(&room, Some("image/png".to_owned()), vec![1, 2, 3]).await?;
        let lines = profile_requests(&requests);
        let upload = lines
            .iter()
            .position(|line| line.contains("/media/v3/upload"));
        let state = lines
            .iter()
            .position(|line| line.contains("/state/m.room.avatar"));
        assert!(
            upload
                .zip(state)
                .is_some_and(|(upload, state)| upload < state),
            "the image should be uploaded before the avatar is set: {lines:?}"
        );
        let avatar = requests.json_body("/state/m.room.avatar");
        assert_eq!(
            avatar.as_ref().and_then(|body| body.get("url")),
            Some(&json!("mxc://localhost/uploaded"))
        );
        assert_eq!(
            avatar
                .as_ref()
                .and_then(|body| body.pointer("/info/mimetype")),
            Some(&json!("image/png"))
        );

        clear_room_avatar(&room).await?;
        let removal = requests.json_body("/state/m.room.avatar");
        assert!(
            removal
                .as_ref()
                .is_some_and(|body| body.get("url").is_none_or(Value::is_null)),
            "the removal should carry no url: {removal:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn changes_beyond_the_power_level_are_refused_before_any_request() {
        let (_client, room, requests) = profile_room(0, StateWrites::Accept).await;

        let error = expect_error(rename_room(&room, "Planning".to_owned()).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error = expect_error(change_room_avatar(&room, None, vec![1, 2, 3]).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error = expect_error(clear_room_avatar(&room).await);
        assert_eq!(error.code, ErrorCode::Forbidden);

        assert!(profile_requests(&requests).is_empty());
    }

    #[tokio::test]
    async fn a_refusal_by_the_server_is_forbidden_too() {
        let (_client, room, _) = profile_room(100, StateWrites::Forbid).await;
        let error = expect_error(rename_room(&room, "Planning".to_owned()).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error = expect_error(change_room_topic(&room, None).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
    }
}
