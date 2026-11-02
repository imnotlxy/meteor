//! What links to rooms and their events are built from.

use matrix_sdk::{Client, ruma::RoomId};

use super::session::current_client;
use crate::{
    dto::RoomPermalinkData,
    error::{HubError, HubResult},
};

/// The alias to prefer for links to the room, and the servers that route its
/// ID as the spec recommends: the server of the most powerful member, then
/// the servers most members are on, three at most.
pub async fn room_permalink(room_id: &str) -> HubResult<RoomPermalinkData> {
    let client = current_client().await?;
    room_permalink_with(&client, room_id).await
}

async fn room_permalink_with(client: &Client, room_id: &str) -> HubResult<RoomPermalinkData> {
    let parsed_room_id = RoomId::parse(room_id)
        .map_err(|error| HubError::invalid(format!("Invalid room id: {error}")))?;
    let room = client
        .get_room(&parsed_room_id)
        .ok_or_else(|| "Room not found".to_string())?;
    // Lazy loading leaves only the members seen in the timeline, which would
    // route through whichever servers spoke last. Offline, those still make a
    // usable link.
    if !room.are_members_synced()
        && let Err(error) = room.sync_members().await
    {
        eprintln!("meteor: loading members for a room link failed: {error}");
    }
    let via = room
        .route()
        .await
        .map_err(|error| HubError::sdk("Failed to find servers for the room link", &error))?;
    let alias = room
        .canonical_alias()
        .or_else(|| room.alt_aliases().into_iter().next());
    Ok(RoomPermalinkData {
        room_id: room.room_id().to_string(),
        alias: alias.map(|alias| alias.to_string()),
        via: via.iter().map(ToString::to_string).collect(),
    })
}

#[cfg(test)]
mod tests {
    use super::room_permalink_with;
    use crate::client::test_homeserver::{Requests, routed_client_with_state};
    use serde_json::{Value, json};

    const ROOM: &str = "!permalink:localhost";

    fn member(user_id: &str) -> Value {
        json!({
            "type": "m.room.member",
            "state_key": user_id,
            "sender": user_id,
            "event_id": format!("$member-{user_id}"),
            "origin_server_ts": 3,
            "content": { "membership": "join" },
        })
    }

    fn power_levels(users: Value) -> Value {
        json!({
            "type": "m.room.power_levels",
            "state_key": "",
            "sender": "@me:localhost",
            "event_id": "$power",
            "origin_server_ts": 3,
            "content": { "users": users },
        })
    }

    #[tokio::test]
    async fn routes_through_the_admin_server_then_the_most_populated_ones() {
        let state = vec![
            member("@admin:admin.example"),
            member("@a:big.example"),
            member("@b:big.example"),
            member("@c:big.example"),
            member("@d:medium.example"),
            member("@e:medium.example"),
            member("@f:small.example"),
            power_levels(json!({ "@admin:admin.example": 100 })),
        ];
        let client = routed_client_with_state(ROOM, state, Requests::default(), |_| None).await;

        let permalink = match room_permalink_with(&client, ROOM).await {
            Ok(permalink) => permalink,
            Err(error) => panic!("building the permalink failed: {error:?}"),
        };

        assert_eq!(permalink.room_id, ROOM);
        assert_eq!(permalink.alias, None);
        assert_eq!(
            permalink.via,
            ["admin.example", "big.example", "medium.example"]
        );
    }

    #[tokio::test]
    async fn prefers_the_canonical_alias() {
        let state = vec![json!({
            "type": "m.room.canonical_alias",
            "state_key": "",
            "sender": "@me:localhost",
            "event_id": "$alias",
            "origin_server_ts": 3,
            "content": { "alias": "#club:localhost" },
        })];
        let client = routed_client_with_state(ROOM, state, Requests::default(), |_| None).await;

        let permalink = match room_permalink_with(&client, ROOM).await {
            Ok(permalink) => permalink,
            Err(error) => panic!("building the permalink failed: {error:?}"),
        };

        assert_eq!(permalink.alias.as_deref(), Some("#club:localhost"));
        assert_eq!(permalink.via, ["localhost"]);
    }
}
