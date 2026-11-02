//! Public room discovery and direct-chat user lookup.

use crate::error::{ErrorCode, HubError, HubResult};
use matrix_sdk::{
    Client, RoomState,
    config::RequestConfig,
    ruma::{
        OwnedRoomOrAliasId, OwnedServerName, OwnedUserId, RoomAliasId, RoomId, RoomOrAliasId,
        ServerName, UInt, UserId,
        api::client::{
            directory::get_public_rooms_filtered::v3::Request as PublicRoomsRequest,
            profile::{AvatarUrl, DisplayName, get_profile::v3::Request as ProfileRequest},
            user_directory::search_users::v3::Request as UserSearchRequest,
        },
        directory::{Filter, PublicRoomsChunk, RoomTypeFilter},
        room::RoomType,
    },
};
use std::{future::Future, time::Duration};

use super::{rooms::push_room_list_update_for_client, session::current_client};
use crate::dto::{DirectChatUserData, DiscoverRoomData};

const DIRECTORY_PAGE_SIZE: u32 = 20;

/// Searches run as the user types, so a slow, failing or rate-limiting server
/// has to give up within seconds instead of the SDK's long default backoff.
const INTERACTIVE_DEADLINE: Duration = Duration::from_secs(8);
const INTERACTIVE_ATTEMPT_TIMEOUT: Duration = Duration::from_secs(5);
/// The SDK counts the first attempt too, so this allows a single retry.
const INTERACTIVE_MAX_ATTEMPTS: usize = 2;

fn interactive_request_config() -> RequestConfig {
    RequestConfig::new()
        .retry_limit(INTERACTIVE_MAX_ATTEMPTS)
        .timeout(INTERACTIVE_ATTEMPT_TIMEOUT)
        .max_retry_time(INTERACTIVE_DEADLINE)
}

/// Bounds the whole operation, including retries and any requests the SDK
/// sends without our request config.
async fn within_deadline<T>(
    deadline: Duration,
    context: &str,
    work: impl Future<Output = HubResult<T>>,
) -> HubResult<T> {
    tokio::time::timeout(deadline, work)
        .await
        .unwrap_or_else(|_| {
            Err(HubError::new(
                ErrorCode::Timeout,
                format!("{context}: no answer within {deadline:?}"),
            ))
        })
}

/// Searches the room directory. With `spaces_only`, entries are limited to
/// spaces. An entered room address is looked up separately by
/// [`lookup_room_address`], so neither request holds back the other.
pub async fn discover_public_rooms(
    homeserver: &str,
    query: &str,
    spaces_only: bool,
) -> HubResult<Vec<DiscoverRoomData>> {
    let client = current_client().await?;
    discover_rooms_with(
        &client,
        homeserver,
        query,
        spaces_only,
        INTERACTIVE_DEADLINE,
    )
    .await
}

async fn discover_rooms_with(
    client: &Client,
    homeserver: &str,
    query: &str,
    spaces_only: bool,
    deadline: Duration,
) -> HubResult<Vec<DiscoverRoomData>> {
    let mut request = PublicRoomsRequest::new();
    request.server = parse_directory_server(homeserver);
    request.limit = Some(UInt::from(DIRECTORY_PAGE_SIZE));
    request.filter = directory_filter(query, spaces_only);
    let context = "Failed to search the room directory";
    let response = within_deadline(deadline, context, async {
        client
            .send(request)
            .with_request_config(interactive_request_config())
            .await
            .map_err(|error| HubError::sdk(context, &error))
    })
    .await?;

    // Not every server honours `room_types`, so the filter is applied here too.
    let mut rooms: Vec<_> = response
        .chunk
        .iter()
        .map(public_room_data)
        .filter(|room| room.is_space || !spaces_only)
        .collect();
    mark_joined_rooms(client, &mut rooms);
    Ok(rooms)
}

/// Resolves a query that is a room address or ID, so rooms missing from the
/// directory, or behind a failing directory, can be joined too. Returns
/// `None` for any other query. `via` names servers that know the room, as a
/// permalink to it does.
pub async fn lookup_room_address(
    query: &str,
    via: &[String],
) -> HubResult<Option<DiscoverRoomData>> {
    let Ok(address) = RoomOrAliasId::parse(query.trim()) else {
        return Ok(None);
    };
    let client = current_client().await?;
    Ok(Some(
        lookup_room_address_with(&client, &address, via, INTERACTIVE_DEADLINE).await,
    ))
}

async fn lookup_room_address_with(
    client: &Client,
    address: &RoomOrAliasId,
    via: &[String],
    deadline: Duration,
) -> DiscoverRoomData {
    // An alias of a joined room is matched locally, so links to joined rooms
    // open offline and without a directory request.
    let known_address = joined_room_with_alias(client, address);
    let address = known_address.as_deref().unwrap_or(address);
    let preview = tokio::time::timeout(deadline, preview_room_address(client, address, via))
        .await
        .ok()
        .flatten();
    // Joining needs only the address, so it stays offered even when the room
    // cannot be previewed (offline, private, or another server's failure).
    let mut room = [preview.unwrap_or_else(|| bare_address_room(address))];
    mark_joined_rooms(client, &mut room);
    let [room] = room;
    room
}

fn bare_address_room(address: &RoomOrAliasId) -> DiscoverRoomData {
    DiscoverRoomData {
        room_id: if address.is_room_id() {
            address.to_string()
        } else {
            String::new()
        },
        name: address.to_string(),
        alias: address.to_string(),
        avatar_url: None,
        is_space: false,
        is_joined: false,
    }
}

fn joined_room_with_alias(client: &Client, address: &RoomOrAliasId) -> Option<OwnedRoomOrAliasId> {
    let alias = <&RoomAliasId>::try_from(address).ok()?;
    client
        .joined_rooms()
        .into_iter()
        .find(|room| {
            room.canonical_alias().as_deref() == Some(alias)
                || room.alt_aliases().iter().any(|known| known == alias)
        })
        .map(|room| room.room_id().to_owned().into())
}

/// The servers to ask about `address`: those a link named, then the one in
/// the address itself.
fn routing_servers(address: &RoomOrAliasId, via: &[String]) -> Vec<OwnedServerName> {
    let mut servers: Vec<OwnedServerName> = via
        .iter()
        .filter_map(|server| ServerName::parse(server).ok())
        .collect();
    if let Some(server) = address.server_name()
        && !servers.iter().any(|known| known == server)
    {
        servers.push(server.to_owned());
    }
    servers
}

fn mark_joined_rooms(client: &Client, rooms: &mut [DiscoverRoomData]) {
    for room in rooms {
        room.is_joined = RoomId::parse(&room.room_id)
            .ok()
            .and_then(|room_id| client.get_room(&room_id))
            .is_some_and(|joined| joined.state() == RoomState::Joined);
    }
}

pub async fn join_discovered_room(room_id_or_alias: &str, via: &[String]) -> HubResult<String> {
    let client = current_client().await?;
    let room_id_or_alias = RoomOrAliasId::parse(room_id_or_alias.trim())
        .map_err(|error| HubError::invalid(format!("Invalid room identifier: {error}")))?;
    let server_names = routing_servers(&room_id_or_alias, via);
    let room = client
        .join_room_by_id_or_alias(room_id_or_alias.as_ref(), &server_names)
        .await
        .map_err(|error| HubError::sdk("Failed to join room", &error))?;

    push_room_list_update_for_client(&client).await;
    Ok(room.room_id().to_string())
}

/// Searches the user directory. An entered full user ID is looked up
/// separately by [`lookup_direct_chat_user`], so neither request holds back
/// the other.
pub async fn search_direct_chat_users(query: &str) -> HubResult<Vec<DirectChatUserData>> {
    let trimmed_query = query.trim();
    if trimmed_query.is_empty() {
        return Ok(Vec::new());
    }
    let client = current_client().await?;
    search_users_with(&client, trimmed_query, INTERACTIVE_DEADLINE).await
}

async fn search_users_with(
    client: &Client,
    trimmed_query: &str,
    deadline: Duration,
) -> HubResult<Vec<DirectChatUserData>> {
    let mut request = UserSearchRequest::new(trimmed_query.to_owned());
    request.limit = UInt::from(20u32);
    let context = "Failed to search the user directory";
    let response = within_deadline(deadline, context, async {
        client
            .send(request)
            .with_request_config(interactive_request_config())
            .await
            .map_err(|error| HubError::sdk(context, &error))
    })
    .await?;

    Ok(response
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
        .collect())
}

/// Offers a query that is a full user ID on its own, so a chat can be
/// started with someone the directory does not list, or while the directory
/// search fails. Returns `None` for any other query.
pub async fn lookup_direct_chat_user(query: &str) -> HubResult<Option<DirectChatUserData>> {
    let Ok(user_id) = UserId::parse(query.trim()) else {
        return Ok(None);
    };
    let client = current_client().await?;
    Ok(Some(
        lookup_user_with(&client, user_id, INTERACTIVE_DEADLINE).await,
    ))
}

/// Profiles can be hidden (403/404) or unreachable, which must not stop
/// anyone from starting a chat with a known user ID.
async fn lookup_user_with(
    client: &Client,
    user_id: OwnedUserId,
    deadline: Duration,
) -> DirectChatUserData {
    let request = ProfileRequest::new(user_id.clone());
    let profile = tokio::time::timeout(
        deadline,
        client
            .send(request)
            .with_request_config(interactive_request_config().force_auth()),
    )
    .await
    .ok()
    .and_then(Result::ok);
    let mxid = user_id.to_string();
    let display_name = profile
        .as_ref()
        .and_then(|profile| profile.get_static::<DisplayName>().ok().flatten())
        .unwrap_or_else(|| mxid.clone());
    let avatar_url = profile
        .as_ref()
        .and_then(|profile| profile.get_static::<AvatarUrl>().ok().flatten())
        .map(|url| url.to_string());
    DirectChatUserData {
        display_name,
        mxid,
        avatar_url,
    }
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

async fn preview_room_address(
    client: &Client,
    room_or_alias: &RoomOrAliasId,
    via: &[String],
) -> Option<DiscoverRoomData> {
    let via = routing_servers(room_or_alias, via);
    let preview = client.get_room_preview(room_or_alias, via).await.ok()?;

    let alias = preview
        .canonical_alias
        .map(|alias| alias.to_string())
        .unwrap_or_else(|| room_or_alias.to_string());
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

#[cfg(test)]
mod tests {
    use super::{
        INTERACTIVE_DEADLINE, directory_filter, discover_rooms_with, lookup_room_address_with,
        lookup_user_with, search_users_with,
    };
    use crate::client::test_homeserver::{Requests, routed_client_with_state};
    use crate::error::ErrorCode;
    use matrix_sdk::{
        Client, SessionMeta, SessionTokens,
        authentication::matrix::MatrixSession,
        config::RequestConfig,
        ruma::{RoomOrAliasId, directory::RoomTypeFilter, owned_device_id, owned_user_id},
    };
    use std::{
        sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        },
        time::{Duration, Instant},
    };
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[test]
    fn directory_filter_limits_to_spaces_on_request() {
        let filter = directory_filter("  ", true);
        assert_eq!(filter.generic_search_term, None);
        assert_eq!(filter.room_types, vec![RoomTypeFilter::Space]);

        let filter = directory_filter(" book ", false);
        assert_eq!(filter.generic_search_term.as_deref(), Some("book"));
        assert!(filter.room_types.is_empty());
    }

    /// Nothing listens on port 1, so every request fails offline.
    const UNREACHABLE_HOMESERVER: &str = "http://127.0.0.1:1";

    const SHORT_DEADLINE: Duration = Duration::from_millis(300);

    async fn client_for(homeserver: &str, config: RequestConfig) -> Client {
        let client = match Client::builder()
            .homeserver_url(homeserver)
            .request_config(config)
            .build()
            .await
        {
            Ok(client) => client,
            Err(error) => panic!("building the client failed: {error:?}"),
        };
        let session = MatrixSession {
            meta: SessionMeta {
                user_id: owned_user_id!("@me:localhost"),
                device_id: owned_device_id!("DEVICE"),
            },
            tokens: SessionTokens {
                access_token: "token".to_owned(),
                refresh_token: None,
            },
        };
        if let Err(error) = client.restore_session(session).await {
            panic!("restoring the session failed: {error:?}");
        }
        client
    }

    async fn offline_client() -> Client {
        client_for(UNREACHABLE_HOMESERVER, RequestConfig::new().disable_retry()).await
    }

    /// Accepts connections but never answers, like an overloaded server.
    /// Uses the SDK's default request config, which retries without limit.
    async fn hanging_client() -> Client {
        let listener = match tokio::net::TcpListener::bind("127.0.0.1:0").await {
            Ok(listener) => listener,
            Err(error) => panic!("binding failed: {error:?}"),
        };
        let address = match listener.local_addr() {
            Ok(address) => address,
            Err(error) => panic!("reading the address failed: {error:?}"),
        };
        tokio::spawn(async move {
            let mut held = Vec::new();
            while let Ok((stream, _)) = listener.accept().await {
                held.push(stream);
            }
        });
        client_for(&format!("http://{address}"), RequestConfig::new()).await
    }

    fn address(address: &str) -> matrix_sdk::ruma::OwnedRoomOrAliasId {
        match RoomOrAliasId::parse(address) {
            Ok(address) => address,
            Err(error) => panic!("invalid address {address}: {error:?}"),
        }
    }

    #[tokio::test]
    async fn a_failed_user_search_is_reported_instead_of_empty() {
        let client = offline_client().await;
        let error = search_users_with(&client, "bob", INTERACTIVE_DEADLINE)
            .await
            .err();
        assert_eq!(error.map(|error| error.code), Some(ErrorCode::Network));
    }

    #[tokio::test]
    async fn a_full_user_id_is_offered_when_its_profile_fails() {
        let client = offline_client().await;
        let user = lookup_user_with(
            &client,
            owned_user_id!("@bob:example.org"),
            INTERACTIVE_DEADLINE,
        )
        .await;
        assert_eq!(user.mxid, "@bob:example.org");
        assert_eq!(user.display_name, "@bob:example.org");
    }

    #[tokio::test]
    async fn a_failed_room_search_is_reported_instead_of_empty() {
        let client = offline_client().await;
        let error = discover_rooms_with(&client, "", "book club", false, INTERACTIVE_DEADLINE)
            .await
            .err();
        assert_eq!(error.map(|error| error.code), Some(ErrorCode::Network));
    }

    #[tokio::test]
    async fn an_alias_of_a_joined_room_resolves_without_the_directory() {
        let state = vec![serde_json::json!({
            "type": "m.room.canonical_alias",
            "state_key": "",
            "sender": "@me:localhost",
            "event_id": "$alias",
            "origin_server_ts": 3,
            "content": { "alias": "#club:localhost", "alt_aliases": ["#old:localhost"] },
        })];
        let requests = Requests::default();
        let client =
            routed_client_with_state("!club:localhost", state, requests.clone(), |_| None).await;

        for alias in ["#club:localhost", "#old:localhost"] {
            let room =
                lookup_room_address_with(&client, &address(alias), &[], INTERACTIVE_DEADLINE).await;
            assert_eq!(room.room_id, "!club:localhost");
            assert!(room.is_joined);
        }
        assert!(
            !requests
                .beyond_sync()
                .iter()
                .any(|line| line.contains("/directory/room/")),
        );
    }

    #[tokio::test]
    async fn a_room_address_is_offered_when_it_cannot_be_previewed() {
        let client = offline_client().await;
        let room = lookup_room_address_with(
            &client,
            &address("#club:example.org"),
            &[],
            INTERACTIVE_DEADLINE,
        )
        .await;
        assert_eq!(room.alias, "#club:example.org");
        assert_eq!(room.room_id, "");

        let room = lookup_room_address_with(
            &client,
            &address("!room:example.org"),
            &[],
            INTERACTIVE_DEADLINE,
        )
        .await;
        assert_eq!(room.room_id, "!room:example.org");
    }

    #[tokio::test]
    async fn a_hanging_user_directory_times_out_within_the_deadline() {
        let client = hanging_client().await;
        let started = Instant::now();
        let error = search_users_with(&client, "bob", SHORT_DEADLINE)
            .await
            .err();
        assert_eq!(error.map(|error| error.code), Some(ErrorCode::Timeout));
        assert!(started.elapsed() < Duration::from_secs(3));
    }

    #[tokio::test]
    async fn a_hanging_room_directory_times_out_within_the_deadline() {
        let client = hanging_client().await;
        let started = Instant::now();
        let error = discover_rooms_with(&client, "", "book", false, SHORT_DEADLINE)
            .await
            .err();
        assert_eq!(error.map(|error| error.code), Some(ErrorCode::Timeout));
        assert!(started.elapsed() < Duration::from_secs(3));
    }

    #[tokio::test]
    async fn exact_lookups_fall_back_within_the_deadline_on_a_hanging_server() {
        let client = hanging_client().await;
        let started = Instant::now();
        let user =
            lookup_user_with(&client, owned_user_id!("@bob:example.org"), SHORT_DEADLINE).await;
        assert_eq!(user.mxid, "@bob:example.org");
        let room =
            lookup_room_address_with(&client, &address("#club:example.org"), &[], SHORT_DEADLINE)
                .await;
        assert_eq!(room.alias, "#club:example.org");
        assert!(started.elapsed() < Duration::from_secs(3));
    }

    /// Answers every directory request with a 500 and counts them.
    async fn failing_client() -> (Client, Arc<AtomicUsize>) {
        let listener = match tokio::net::TcpListener::bind("127.0.0.1:0").await {
            Ok(listener) => listener,
            Err(error) => panic!("binding failed: {error:?}"),
        };
        let address = match listener.local_addr() {
            Ok(address) => address,
            Err(error) => panic!("reading the address failed: {error:?}"),
        };
        let requests = Arc::new(AtomicUsize::new(0));
        let counter = requests.clone();
        tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let counter = counter.clone();
                tokio::spawn(async move {
                    let mut buffer = [0u8; 8192];
                    while let Ok(read) = stream.read(&mut buffer).await {
                        if read == 0 {
                            break;
                        }
                        let request = String::from_utf8_lossy(&buffer[..read]);
                        if request.contains("/user_directory/search")
                            || request.contains("/publicRooms")
                        {
                            counter.fetch_add(1, Ordering::SeqCst);
                        }
                        let (status, body) = if request.starts_with("GET /_matrix/client/versions")
                        {
                            ("200 OK", r#"{"versions":["v1.11"]}"#)
                        } else {
                            (
                                "500 Internal Server Error",
                                r#"{"errcode":"M_UNKNOWN","error":"down"}"#,
                            )
                        };
                        let response = format!(
                            "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{body}",
                            body.len()
                        );
                        if stream.write_all(response.as_bytes()).await.is_err() {
                            break;
                        }
                    }
                });
            }
        });
        let client = client_for(&format!("http://{address}"), RequestConfig::new()).await;
        (client, requests)
    }

    #[tokio::test]
    async fn a_failing_directory_is_retried_only_once() {
        let (client, requests) = failing_client().await;
        let error = search_users_with(&client, "bob", INTERACTIVE_DEADLINE)
            .await
            .err();
        assert_eq!(error.map(|error| error.code), Some(ErrorCode::Server));
        assert_eq!(requests.load(Ordering::SeqCst), 2);

        requests.store(0, Ordering::SeqCst);
        let error = discover_rooms_with(&client, "", "book", false, INTERACTIVE_DEADLINE)
            .await
            .err();
        assert_eq!(error.map(|error| error.code), Some(ErrorCode::Server));
        assert_eq!(requests.load(Ordering::SeqCst), 2);
    }
}
