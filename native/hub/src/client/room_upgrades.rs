//! Room upgrades: the links between a room's versions that the room list and
//! timeline show, and following a replaced room to its successor.

use super::{rooms::push_room_list_update_for_client, session::current_client};
use crate::dto::{RoomPredecessorData, RoomSuccessorData};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client, Room, RoomState,
    ruma::{
        OwnedRoomId, OwnedServerName, RoomId, RoomOrAliasId, RoomVersionId,
        api::client::{
            discovery::get_capabilities::v3::{RoomVersionStability, RoomVersionsCapability},
            room::upgrade_room::v3::Request as UpgradeRoomRequest,
        },
        events::StateEventType,
        events::room::tombstone::RoomTombstoneEventContent,
    },
};
use matrix_sdk_ui::room_list_service::{RoomListItem, filters::new_filter_deduplicate_versions};

/// How a room relates to the other versions of itself.
pub(super) struct RoomVersionLinks {
    pub successor: Option<RoomSuccessorData>,
    pub predecessor: Option<RoomPredecessorData>,
    pub is_outdated_version: bool,
}

pub(super) fn room_version_links(room: &Room) -> RoomVersionLinks {
    let successor = room.successor_room().map(|successor| RoomSuccessorData {
        room_id: successor.room_id.to_string(),
    });
    let predecessor = room
        .predecessor_room()
        .map(|predecessor| RoomPredecessorData {
            room_id: predecessor.room_id.to_string(),
            via: creator_servers(room),
        });
    // The SDK's own room list hides the same rooms, so the choice of which
    // version stands for a room matches other clients.
    let is_outdated_version = successor.is_some()
        && !new_filter_deduplicate_versions()(&RoomListItem::from(room.clone()));
    RoomVersionLinks {
        successor,
        predecessor,
        is_outdated_version,
    }
}

/// The servers of the users who created the room, which took part in the
/// upgrade and so know the old room too.
fn creator_servers(room: &Room) -> Vec<String> {
    let mut servers: Vec<String> = Vec::new();
    for creator in room.creators().unwrap_or_default() {
        let server = creator.server_name().to_string();
        if !servers.contains(&server) {
            servers.push(server);
        }
    }
    servers
}

/// Joins the room that replaced `room_id`, unless the user is in it
/// already, and returns its ID.
pub async fn join_successor_room(room_id: &str) -> HubResult<String> {
    let client = current_client().await?;
    let (successor_id, joined_now) = join_successor_room_with(&client, room_id).await?;
    if joined_now {
        push_room_list_update_for_client(&client).await;
    }
    Ok(successor_id)
}

/// Also returns whether the room was joined just now.
async fn join_successor_room_with(client: &Client, room_id: &str) -> HubResult<(String, bool)> {
    let room_id = RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room ID: {error}")))?;
    let room = client
        .get_room(&room_id)
        .ok_or_else(|| HubError::not_found("Room not found"))?;
    let successor = room
        .successor_room()
        .ok_or_else(|| HubError::invalid("The room has not been replaced"))?;
    if client
        .get_room(&successor.room_id)
        .is_some_and(|known| known.state() == RoomState::Joined)
    {
        return Ok((successor.room_id.to_string(), false));
    }

    let via = tombstone_sender_server(&room)
        .await
        .into_iter()
        .collect::<Vec<_>>();
    let joined = client
        .join_room_by_id_or_alias(<&RoomOrAliasId>::from(&*successor.room_id), &via)
        .await
        .map_err(|error| HubError::sdk("Failed to join the new room", &error))?;
    Ok((joined.room_id().to_string(), true))
}

/// The server of whoever upgraded the room, which certainly is in the new
/// room.
async fn tombstone_sender_server(room: &Room) -> Option<OwnedServerName> {
    let event = room
        .get_state_event_static::<RoomTombstoneEventContent>()
        .await
        .ok()??
        .deserialize()
        .ok()?;
    Some(event.sender().server_name().to_owned())
}

/// The room's version and the one to upgrade it to, when the user may
/// upgrade it and the server recommends a newer version.
pub(super) async fn room_upgrade_offer(
    client: &Client,
    room: &Room,
) -> Option<(RoomVersionId, RoomVersionId)> {
    if room.state() != RoomState::Joined || room.is_tombstoned() {
        return None;
    }
    let user_id = client.user_id()?;
    let may_upgrade = room
        .power_levels_or_default()
        .await
        .user_can_send_state(user_id, StateEventType::RoomTombstone);
    if !may_upgrade {
        return None;
    }
    let current = room.version()?;
    let versions = client
        .homeserver_capabilities()
        .room_versions()
        .await
        .ok()?;
    let target = upgrade_target(&current, &versions)?;
    Some((current, target))
}

/// The server's default version, if it is newer than `current`, or, when
/// either version is experimental, if `current` is not a stable version the
/// server supports.
fn upgrade_target(
    current: &RoomVersionId,
    versions: &RoomVersionsCapability,
) -> Option<RoomVersionId> {
    let default = &versions.default;
    if default == current {
        return None;
    }
    let current_is_stable = matches!(
        versions.available.get(current),
        Some(RoomVersionStability::Stable)
    );
    let offers = match (version_number(current), version_number(default)) {
        (Some(current), Some(default)) => default > current,
        _ => !current_is_stable,
    };
    offers.then(|| default.clone())
}

/// Stable room versions are plain numbers; experimental ones are not.
fn version_number(version: &RoomVersionId) -> Option<u32> {
    version.as_str().parse().ok()
}

/// Upgrades the room to the version [`room_upgrade_offer`] offers and
/// returns the new room's ID.
pub async fn upgrade_room(room_id: &str) -> HubResult<String> {
    let client = current_client().await?;
    let replacement = upgrade_room_with(&client, room_id).await?;
    push_room_list_update_for_client(&client).await;
    Ok(replacement.to_string())
}

async fn upgrade_room_with(client: &Client, room_id: &str) -> HubResult<OwnedRoomId> {
    let room_id = RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room ID: {error}")))?;
    let room = client
        .get_room(&room_id)
        .ok_or_else(|| HubError::not_found("Room not found"))?;
    let (_, target) = room_upgrade_offer(client, &room)
        .await
        .ok_or_else(|| HubError::invalid("The room cannot be upgraded"))?;
    let response = client
        .send(UpgradeRoomRequest::new(room_id, target))
        .await
        .map_err(|error| HubError::sdk("Failed to upgrade the room", &error))?;
    // The server already made the user a member of the new room. Joining it
    // again is a no-op there and makes it known here before sync brings it,
    // so the app can open it right away. The upgrade itself cannot be undone,
    // so a failed join must not report it as failed; opening the room link
    // joins again or waits for sync.
    if let Err(error) = client.join_room_by_id(&response.replacement_room).await {
        eprintln!("meteor: joining the room that replaced an upgraded room failed: {error}");
    }
    Ok(response.replacement_room)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::test_homeserver::{OWN_USER_ID, Requests, Route, routed_client_with_state};
    use serde_json::{Value, json};

    const ROOM_ID: &str = "!upgraded:localhost";
    const SUCCESSOR_ID: &str = "!successor:localhost";

    fn tombstone(sender: &str) -> Value {
        json!({
            "type": "m.room.tombstone",
            "state_key": "",
            "sender": sender,
            "event_id": "$tombstone",
            "origin_server_ts": 2,
            "content": {
                "body": "This room has been replaced",
                "replacement_room": SUCCESSOR_ID,
            },
        })
    }

    fn create_with_predecessor(sender: &str) -> Value {
        json!({
            "type": "m.room.create",
            "state_key": "",
            "sender": sender,
            "event_id": "$successor-create",
            "origin_server_ts": 1,
            "content": {
                "room_version": "11",
                "predecessor": { "room_id": "!old:elsewhere.example" },
            },
        })
    }

    async fn client_with_state(state: Vec<Value>) -> (Client, Requests) {
        let requests = Requests::default();
        let client = routed_client_with_state(ROOM_ID, state, requests.clone(), |line| {
            (line.starts_with("POST") && line.contains("/join/"))
                .then(|| Route::ok(json!({ "room_id": SUCCESSOR_ID })))
        })
        .await;
        (client, requests)
    }

    fn room(client: &Client) -> Room {
        let room_id = match RoomId::parse(ROOM_ID) {
            Ok(room_id) => room_id,
            Err(error) => panic!("invalid test room ID: {error}"),
        };
        match client.get_room(&room_id) {
            Some(room) => room,
            None => panic!("the test room was not synced"),
        }
    }

    #[tokio::test]
    async fn a_tombstoned_room_links_to_its_successor_and_stays_listed() {
        let (client, _) = client_with_state(vec![tombstone("@admin:upgrader.example")]).await;
        let links = room_version_links(&room(&client));
        assert_eq!(
            links.successor,
            Some(RoomSuccessorData {
                room_id: SUCCESSOR_ID.to_owned(),
            })
        );
        assert_eq!(links.predecessor, None);
        assert!(
            !links.is_outdated_version,
            "a room whose successor is not joined yet must stay in the list"
        );
    }

    #[tokio::test]
    async fn a_room_without_upgrades_has_no_links() {
        let (client, _) = client_with_state(Vec::new()).await;
        let links = room_version_links(&room(&client));
        assert_eq!(links.successor, None);
        assert_eq!(links.predecessor, None);
        assert!(!links.is_outdated_version);
    }

    #[tokio::test]
    async fn a_successor_links_back_through_its_creator_server() {
        let (client, _) =
            client_with_state(vec![create_with_predecessor("@admin:upgrader.example")]).await;
        let links = room_version_links(&room(&client));
        assert_eq!(
            links.predecessor,
            Some(RoomPredecessorData {
                room_id: "!old:elsewhere.example".to_owned(),
                via: vec!["upgrader.example".to_owned()],
            })
        );
    }

    #[tokio::test]
    async fn joining_the_successor_goes_through_the_upgrader_server() {
        let (client, requests) =
            client_with_state(vec![tombstone("@admin:upgrader.example")]).await;
        let joined = match join_successor_room_with(&client, ROOM_ID).await {
            Ok((joined, _)) => joined,
            Err(error) => panic!("joining the successor failed: {error}"),
        };
        assert_eq!(joined, SUCCESSOR_ID);
        let join = requests
            .beyond_sync()
            .into_iter()
            .find(|line| line.contains("/join/"));
        match join {
            Some(line) => assert!(
                line.contains("server_name=upgrader.example")
                    || line.contains("via=upgrader.example"),
                "the join named no server of the upgrader: {line}"
            ),
            None => panic!("no join was sent"),
        }
        assert!(
            room_version_links(&room(&client)).is_outdated_version,
            "once the successor is joined, the old room leaves the list"
        );
    }

    #[tokio::test]
    async fn a_room_that_was_not_replaced_has_no_successor_to_join() {
        let (client, requests) = client_with_state(Vec::new()).await;
        match join_successor_room_with(&client, ROOM_ID).await {
            Err(error) => assert_eq!(error.code, crate::error::ErrorCode::Invalid),
            Ok((joined, _)) => panic!("joined {joined} for a room that was not replaced"),
        }
        assert!(
            requests
                .beyond_sync()
                .iter()
                .all(|line| !line.contains("/join/")),
            "no join may be sent"
        );
    }

    fn power_levels(tombstone_level: u32) -> Value {
        json!({
            "type": "m.room.power_levels",
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": "$power-levels",
            "origin_server_ts": 1,
            "content": {
                "users": { OWN_USER_ID: 50 },
                "events": { "m.room.tombstone": tombstone_level },
            },
        })
    }

    /// A server whose default room version is 11, recording requests and
    /// answering capabilities, upgrades and joins.
    async fn upgradable_client(state: Vec<Value>) -> (Client, Requests) {
        let requests = Requests::default();
        let client = routed_client_with_state(ROOM_ID, state, requests.clone(), |line| {
            if line.starts_with("GET") && line.contains("/capabilities") {
                Some(Route::ok(json!({ "capabilities": {
                    "m.room_versions": {
                        "default": "11",
                        "available": { "10": "stable", "11": "stable", "org.example.12": "unstable" },
                    },
                }})))
            } else if line.starts_with("POST") && line.contains("/upgrade") {
                Some(Route::ok(json!({ "replacement_room": SUCCESSOR_ID })))
            } else if line.starts_with("POST") && line.contains("/join") {
                Some(Route::ok(json!({ "room_id": SUCCESSOR_ID })))
            } else {
                None
            }
        })
        .await;
        (client, requests)
    }

    fn versions(
        default: &str,
        available: &[(&str, RoomVersionStability)],
    ) -> RoomVersionsCapability {
        RoomVersionsCapability::new(
            RoomVersionId::try_from(default).unwrap_or(RoomVersionId::V1),
            available
                .iter()
                .filter_map(|(version, stability)| {
                    RoomVersionId::try_from(*version)
                        .ok()
                        .map(|version| (version, stability.clone()))
                })
                .collect(),
        )
    }

    #[test]
    fn only_a_newer_default_or_an_unstable_room_version_is_an_upgrade() {
        let stable = |version| (version, RoomVersionStability::Stable);
        let server = versions("11", &[stable("10"), stable("11"), stable("12")]);
        assert_eq!(
            upgrade_target(&RoomVersionId::V10, &server),
            Some(RoomVersionId::V11)
        );
        assert_eq!(upgrade_target(&RoomVersionId::V11, &server), None);
        assert_eq!(
            upgrade_target(&RoomVersionId::V12, &server),
            None,
            "a room newer than the default must not be downgraded"
        );
        let without_twelve = versions("11", &[stable("10"), stable("11")]);
        assert_eq!(
            upgrade_target(&RoomVersionId::V12, &without_twelve),
            None,
            "a numbered version the server does not list must not be downgraded either"
        );
        let experimental = match RoomVersionId::try_from("org.example.13") {
            Ok(version) => version,
            Err(error) => panic!("invalid room version: {error}"),
        };
        assert_eq!(
            upgrade_target(&experimental, &server),
            Some(RoomVersionId::V11),
            "a room on a version the server does not call stable moves to the default"
        );
    }

    #[tokio::test]
    async fn an_admin_is_offered_the_server_default_and_upgrades_to_it() {
        let (client, requests) = upgradable_client(vec![power_levels(50)]).await;
        let room = room(&client);
        assert_eq!(
            room_upgrade_offer(&client, &room).await,
            Some((RoomVersionId::V10, RoomVersionId::V11))
        );
        match upgrade_room_with(&client, ROOM_ID).await {
            Ok(replacement) => assert_eq!(replacement.as_str(), SUCCESSOR_ID),
            Err(error) => panic!("upgrading failed: {error}"),
        }
        assert_eq!(
            requests
                .json_body("/upgrade")
                .map(|body| body["new_version"].clone()),
            Some(json!("11"))
        );
        assert!(
            client
                .get_room(<&RoomId>::try_from(SUCCESSOR_ID).unwrap_or(room.room_id()))
                .is_some_and(|successor| successor.state() == RoomState::Joined),
            "the new room must be known as joined before sync brings it"
        );
    }

    #[tokio::test]
    async fn a_member_who_may_not_send_the_tombstone_is_offered_no_upgrade() {
        let (client, requests) = upgradable_client(vec![power_levels(100)]).await;
        assert_eq!(room_upgrade_offer(&client, &room(&client)).await, None);
        match upgrade_room_with(&client, ROOM_ID).await {
            Err(error) => assert_eq!(error.code, crate::error::ErrorCode::Invalid),
            Ok(replacement) => panic!("upgraded to {replacement} without permission"),
        }
        assert!(requests.json_bodies("/upgrade").is_empty());
    }
}
