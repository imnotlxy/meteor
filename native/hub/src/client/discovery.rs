//! Public room discovery and direct-chat user lookup.

use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client,
    room_directory_search::{RoomDescription, RoomDirectorySearch},
    ruma::{
        RoomOrAliasId, ServerName, UserId,
        api::client::profile::{AvatarUrl, DisplayName},
    },
};

use super::{rooms::push_room_list_update_for_client, session::current_client};
use crate::dto::{DirectChatUserData, DiscoverRoomData};

pub async fn discover_public_rooms(homeserver: &str, query: &str) -> Vec<DiscoverRoomData> {
    let Ok(client) = current_client().await else {
        return Vec::new();
    };

    let trimmed_query = query.trim();
    let mut rooms = Vec::new();

    if trimmed_query.starts_with('#')
        && let Some(room) = preview_room_alias(&client, trimmed_query).await
    {
        rooms.push(room);
    }

    let via_server = parse_directory_server(homeserver);
    let mut search = RoomDirectorySearch::new(client.as_ref().clone());
    if search
        .search(search_filter(trimmed_query), 20, via_server)
        .await
        .is_err()
    {
        return rooms;
    }

    let (results, _) = search.results();
    for room in results.iter() {
        push_unique_room(&mut rooms, room_description_data(room));
    }

    rooms
}

pub async fn join_discovered_room(room_id_or_alias: &str) -> HubResult<String> {
    let client = current_client().await?;
    let room_id_or_alias = RoomOrAliasId::parse(room_id_or_alias.trim())
        .map_err(|error| HubError::invalid(format!("Invalid room identifier: {error}")))?;
    let server_names = room_id_or_alias
        .server_name()
        .map(|server| vec![server.to_owned()])
        .unwrap_or_default();
    let room = client
        .join_room_by_id_or_alias(room_id_or_alias.as_ref(), &server_names)
        .await
        .map_err(|error| HubError::sdk("Failed to join room", &error))?;

    push_room_list_update_for_client(&client).await;
    Ok(room.room_id().to_string())
}

pub async fn search_direct_chat_users(query: &str) -> Vec<DirectChatUserData> {
    let trimmed_query = query.trim();
    if trimmed_query.is_empty() {
        return Vec::new();
    }

    let Ok(client) = current_client().await else {
        return Vec::new();
    };

    let Ok(response) = client.search_users(trimmed_query, 20).await else {
        return Vec::new();
    };

    let users: Vec<DirectChatUserData> = response
        .results
        .into_iter()
        .map(|user| {
            let mxid = user.user_id.to_string();
            DirectChatUserData {
                display_name: user.display_name.unwrap_or_else(|| mxid.clone()),
                mxid,
                avatar_url: user.avatar_url.map(|url| url.to_string()),
            }
        })
        .collect();

    if !users.is_empty() || !trimmed_query.starts_with('@') {
        return users;
    }

    let Ok(user_id) = UserId::parse(trimmed_query) else {
        return Vec::new();
    };
    let Ok(display_name) = client
        .account()
        .fetch_profile_field_of_static::<DisplayName>(user_id.clone())
        .await
    else {
        return Vec::new();
    };
    let mxid = user_id.to_string();
    let avatar_url = client
        .account()
        .fetch_profile_field_of_static::<AvatarUrl>(user_id)
        .await
        .ok()
        .flatten()
        .map(|url| url.to_string());

    vec![DirectChatUserData {
        display_name: display_name.unwrap_or_else(|| mxid.clone()),
        mxid,
        avatar_url,
    }]
}

fn parse_directory_server(homeserver: &str) -> Option<matrix_sdk::ruma::OwnedServerName> {
    let homeserver = homeserver.trim();
    if homeserver.is_empty() {
        return None;
    }

    let server = homeserver
        .strip_prefix("https://")
        .or_else(|| homeserver.strip_prefix("http://"))
        .unwrap_or(homeserver)
        .trim_end_matches('/');
    ServerName::parse(server).ok()
}

fn search_filter(query: &str) -> Option<String> {
    let query = query.trim();
    if query.is_empty() {
        None
    } else {
        Some(query.to_owned())
    }
}

async fn preview_room_alias(client: &Client, query: &str) -> Option<DiscoverRoomData> {
    let room_or_alias = RoomOrAliasId::parse(query).ok()?;
    let via = room_or_alias
        .server_name()
        .map(|server| vec![server.to_owned()])
        .unwrap_or_default();
    let preview = client
        .get_room_preview(room_or_alias.as_ref(), via)
        .await
        .ok()?;

    let alias = preview
        .canonical_alias
        .map(|alias| alias.to_string())
        .unwrap_or_else(|| query.to_owned());
    let name = preview.name.unwrap_or_else(|| alias.clone());
    let avatar_url = preview.avatar_url.map(|url| url.to_string());
    let room_id = preview.room_id.to_string();

    Some(DiscoverRoomData {
        room_id,
        name,
        alias,
        avatar_url,
    })
}

fn room_description_data(room: &RoomDescription) -> DiscoverRoomData {
    let alias = room
        .alias
        .as_ref()
        .map(ToString::to_string)
        .unwrap_or_else(|| room.room_id.to_string());
    let name = room.name.clone().unwrap_or_else(|| alias.clone());
    let avatar_url = room.avatar_url.as_ref().map(ToString::to_string);
    let room_id = room.room_id.to_string();

    DiscoverRoomData {
        room_id,
        name,
        alias,
        avatar_url,
    }
}

fn push_unique_room(rooms: &mut Vec<DiscoverRoomData>, room: DiscoverRoomData) {
    if rooms.iter().any(|existing| existing.alias == room.alias) {
        return;
    }
    rooms.push(room);
}
