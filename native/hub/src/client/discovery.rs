//! Public room discovery and direct-chat user lookup.

use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client, RoomState,
    ruma::{
        RoomId, RoomOrAliasId, ServerName, UInt, UserId,
        api::client::{
            directory::get_public_rooms_filtered::v3::Request as PublicRoomsRequest,
            profile::{AvatarUrl, DisplayName},
        },
        directory::{Filter, PublicRoomsChunk, RoomTypeFilter},
        room::RoomType,
    },
};

use super::{rooms::push_room_list_update_for_client, session::current_client};
use crate::dto::{DirectChatUserData, DiscoverRoomData};

const DIRECTORY_PAGE_SIZE: u32 = 20;

/// Searches the room directory. A query that is a room address or ID is also
/// previewed directly, so rooms and spaces missing from the directory can be
/// joined too. With `spaces_only`, directory entries are limited to spaces.
pub async fn discover_public_rooms(
    homeserver: &str,
    query: &str,
    spaces_only: bool,
) -> Vec<DiscoverRoomData> {
    let Ok(client) = current_client().await else {
        return Vec::new();
    };

    let trimmed_query = query.trim();
    let mut rooms = Vec::new();

    if let Some(room) = preview_room_address(&client, trimmed_query).await {
        rooms.push(room);
    }

    let mut request = PublicRoomsRequest::new();
    request.server = parse_directory_server(homeserver);
    request.limit = Some(UInt::from(DIRECTORY_PAGE_SIZE));
    request.filter = directory_filter(trimmed_query, spaces_only);
    // A failed directory search still leaves the previewed address to join.
    if let Ok(response) = client.public_rooms_filtered(request).await {
        // Not every server honours `room_types`, so the filter is applied here too.
        for room in response
            .chunk
            .iter()
            .map(public_room_data)
            .filter(|room| room.is_space || !spaces_only)
        {
            push_unique_room(&mut rooms, room);
        }
    }

    mark_joined_rooms(&client, &mut rooms);
    rooms
}

fn mark_joined_rooms(client: &Client, rooms: &mut [DiscoverRoomData]) {
    for room in rooms {
        room.is_joined = RoomId::parse(&room.room_id)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
            .is_some_and(|joined| joined.state() == RoomState::Joined);
    }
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

fn directory_filter(query: &str, spaces_only: bool) -> Filter {
    let mut filter = Filter::new();
    filter.generic_search_term = Some(query.trim())
        .filter(|query| !query.is_empty())
        .map(ToOwned::to_owned);
    if spaces_only {
        filter.room_types = vec![RoomTypeFilter::Space];
    }
    filter
}

async fn preview_room_address(client: &Client, query: &str) -> Option<DiscoverRoomData> {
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
        is_space: preview.room_type == Some(RoomType::Space),
        is_joined: false,
    })
}

fn public_room_data(room: &PublicRoomsChunk) -> DiscoverRoomData {
    let alias = room
        .canonical_alias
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
        is_space: room.room_type == Some(RoomType::Space),
        is_joined: false,
    }
}

fn push_unique_room(rooms: &mut Vec<DiscoverRoomData>, room: DiscoverRoomData) {
    if rooms
        .iter()
        .any(|existing| existing.room_id == room.room_id || existing.alias == room.alias)
    {
        return;
    }
    rooms.push(room);
}

#[cfg(test)]
mod tests {
    use super::directory_filter;
    use matrix_sdk::ruma::directory::RoomTypeFilter;

    #[test]
    fn directory_filter_limits_to_spaces_on_request() {
        let filter = directory_filter("  ", true);
        assert_eq!(filter.generic_search_term, None);
        assert_eq!(filter.room_types, vec![RoomTypeFilter::Space]);

        let filter = directory_filter(" book ", false);
        assert_eq!(filter.generic_search_term.as_deref(), Some("book"));
        assert!(filter.room_types.is_empty());
    }
}
