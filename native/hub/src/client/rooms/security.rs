//! A room's security and privacy settings: who may join, who may read its
//! history, encryption, publishing in the room directory and its addresses.

use super::lookup::joined_room;
use super::profile::{current_state_event_id, ensure_can_send_state, wait_for_replaced_state};
use crate::client::session::lifecycle::current_client;
use crate::client::session::lifecycle::own_user_id;
use crate::dto::{
    AddedRoomAliasData, HistoryVisibilityData, JoinRuleData, RoomSecurityPermissionsData,
    RoomSecuritySettingsData, SpaceChoiceData,
};
use crate::error::{HubError, HubResult};
use matrix_sdk::{
    Client, Room,
    ruma::{
        OwnedRoomAliasId, OwnedRoomId, RoomAliasId, RoomId, UserId,
        api::{
            client::room::{Visibility, aliases},
            error::ErrorKind,
        },
        events::{
            StateEventType,
            room::{
                history_visibility::HistoryVisibility,
                join_rules::{AllowRule, JoinRule, Restricted},
                power_levels::RoomPowerLevels,
            },
        },
    },
};

pub async fn room_security_settings(room_id: &str) -> HubResult<RoomSecuritySettingsData> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    security_settings(&client, &room).await
}

pub(in crate::client) async fn security_settings(
    client: &Client,
    room: &Room,
) -> HubResult<RoomSecuritySettingsData> {
    let own_user_id = own_user_id(client)?.to_owned();
    let (is_published_in_directory, local_aliases, is_encrypted) = tokio::join!(
        directory_visibility(room),
        local_aliases(client, room),
        encryption(room)
    );
    let join_rule = room.join_rule();
    let rules = room.version().and_then(|version| version.rules());

    Ok(RoomSecuritySettingsData {
        join_rule: join_rule_data(join_rule.as_ref()),
        allowed_space_ids: allowed_room_ids(join_rule.as_ref())
            .map(ToString::to_string)
            .collect(),
        supports_restricted: rules.is_some_and(|rules| rules.authorization.restricted_join_rule),
        history_visibility: history_visibility_data(&room.history_visibility_or_default()),
        is_encrypted,
        is_published_in_directory,
        canonical_alias: room.canonical_alias().map(|alias| alias.to_string()),
        alt_aliases: room.alt_aliases().iter().map(ToString::to_string).collect(),
        local_aliases,
        alias_server_name: own_user_id.server_name().to_string(),
        joined_spaces: joined_spaces(client).await,
        permissions: room_security_permissions(&room.power_levels_or_default().await, &own_user_id),
    })
}

pub(in crate::client) fn room_security_permissions(
    power_levels: &RoomPowerLevels,
    user_id: &UserId,
) -> RoomSecurityPermissionsData {
    let can_send = |event_type| power_levels.user_can_send_state(user_id, event_type);
    RoomSecurityPermissionsData {
        can_change_join_rule: can_send(StateEventType::RoomJoinRules),
        can_change_history_visibility: can_send(StateEventType::RoomHistoryVisibility),
        can_enable_encryption: can_send(StateEventType::RoomEncryption),
        can_change_main_address: can_send(StateEventType::RoomCanonicalAlias),
    }
}

/// The SDK leaves the state unknown when sync did not confirm encryption
/// soon after it was enabled; it is then asked from the homeserver, since
/// reading it as unencrypted would offer to enable it again.
async fn encryption(room: &Room) -> Option<bool> {
    match room.latest_encryption_state().await {
        Ok(state) => Some(state.is_encrypted()),
        Err(error) => {
            eprintln!("meteor: confirming the room's encryption failed: {error}");
            let state = room.encryption_state();
            (!state.is_unknown()).then(|| state.is_encrypted())
        }
    }
}

/// Offline, or on a homeserver that refuses to tell, the page still shows
/// everything else.
async fn directory_visibility(room: &Room) -> Option<bool> {
    match room.privacy_settings().get_room_visibility().await {
        Ok(visibility) => Some(visibility == Visibility::Public),
        Err(error) => {
            eprintln!("meteor: loading the room directory visibility failed: {error}");
            None
        }
    }
}

async fn local_aliases(client: &Client, room: &Room) -> Option<Vec<String>> {
    match client
        .send(aliases::v3::Request::new(room.room_id().to_owned()))
        .await
    {
        Ok(response) => Some(response.aliases.iter().map(ToString::to_string).collect()),
        Err(error) => {
            eprintln!("meteor: loading the room's local addresses failed: {error}");
            None
        }
    }
}

async fn joined_spaces(client: &Client) -> Vec<SpaceChoiceData> {
    let mut spaces = Vec::new();
    for room in client.joined_rooms() {
        if !room.is_space() {
            continue;
        }
        let name = room
            .cached_display_name()
            .map(|name| name.to_string())
            .or_else(|| room.name())
            .unwrap_or_else(|| room.room_id().to_string());
        spaces.push(SpaceChoiceData {
            room_id: room.room_id().to_string(),
            name,
        });
    }
    spaces.sort_by_cached_key(|space| space.name.to_lowercase());
    spaces
}

fn join_rule_data(join_rule: Option<&JoinRule>) -> JoinRuleData {
    match join_rule {
        // Rooms without a join rule are invite-only by the spec, and
        // `private` is reserved but behaves like `invite` on every server.
        None | Some(JoinRule::Invite | JoinRule::Private) => JoinRuleData::Invite,
        Some(JoinRule::Knock) => JoinRuleData::Knock,
        Some(JoinRule::Public) => JoinRuleData::Public,
        Some(JoinRule::Restricted(_)) => JoinRuleData::Restricted,
        Some(JoinRule::KnockRestricted(_)) => JoinRuleData::KnockRestricted,
        Some(_) => JoinRuleData::Other,
    }
}

fn allowed_room_ids(join_rule: Option<&JoinRule>) -> impl Iterator<Item = &OwnedRoomId> {
    let allow = match join_rule {
        Some(JoinRule::Restricted(restricted) | JoinRule::KnockRestricted(restricted)) => {
            restricted.allow.as_slice()
        }
        _ => &[],
    };
    allow.iter().filter_map(|rule| match rule {
        AllowRule::RoomMembership(membership) => Some(&membership.room_id),
        _ => None,
    })
}

/// Values this client does not know count as `shared`, as the spec asks.
fn history_visibility_data(visibility: &HistoryVisibility) -> HistoryVisibilityData {
    match visibility {
        HistoryVisibility::WorldReadable => HistoryVisibilityData::WorldReadable,
        HistoryVisibility::Invited => HistoryVisibilityData::Invited,
        HistoryVisibility::Joined => HistoryVisibilityData::Joined,
        _ => HistoryVisibilityData::Shared,
    }
}

fn join_rule(kind: JoinRuleData, allowed_space_ids: &[String]) -> HubResult<JoinRule> {
    let restricted = || -> HubResult<Restricted> {
        if allowed_space_ids.is_empty() {
            return Err(HubError::invalid("Choose at least one space"));
        }
        let allow = allowed_space_ids
            .iter()
            .map(|space_id| {
                RoomId::parse(space_id)
                    .map(AllowRule::room_membership)
                    .map_err(|error| HubError::invalid(format!("Invalid space id: {error}")))
            })
            .collect::<HubResult<Vec<_>>>()?;
        Ok(Restricted::new(allow))
    };
    Ok(match kind {
        JoinRuleData::Invite => JoinRule::Invite,
        JoinRuleData::Knock => JoinRule::Knock,
        JoinRuleData::Public => JoinRule::Public,
        JoinRuleData::Restricted => JoinRule::Restricted(restricted()?),
        JoinRuleData::KnockRestricted => JoinRule::KnockRestricted(restricted()?),
        JoinRuleData::Other => return Err(HubError::invalid("Unknown join rule")),
    })
}

fn history_visibility(visibility: HistoryVisibilityData) -> HistoryVisibility {
    match visibility {
        HistoryVisibilityData::WorldReadable => HistoryVisibility::WorldReadable,
        HistoryVisibilityData::Shared => HistoryVisibility::Shared,
        HistoryVisibilityData::Invited => HistoryVisibility::Invited,
        HistoryVisibilityData::Joined => HistoryVisibility::Joined,
    }
}

pub async fn set_room_join_rule(
    room_id: &str,
    kind: JoinRuleData,
    allowed_space_ids: Vec<String>,
) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    change_join_rule(&room, join_rule(kind, &allowed_space_ids)?).await
}

pub async fn set_room_history_visibility(
    room_id: &str,
    visibility: HistoryVisibilityData,
) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    change_history_visibility(&room, history_visibility(visibility)).await
}

pub async fn enable_room_encryption(room_id: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    encrypt_room(&room).await
}

pub async fn set_room_directory_visibility(room_id: &str, published: bool) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    publish_in_directory(&room, published).await
}

pub async fn add_room_alias(room_id: &str, localpart: &str) -> HubResult<AddedRoomAliasData> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    add_alias(&client, &room, localpart).await
}

pub async fn remove_room_alias(room_id: &str, alias: &str) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    remove_alias(&room, &parse_alias(alias)?).await
}

pub async fn set_room_canonical_alias(room_id: &str, alias: Option<String>) -> HubResult<()> {
    let client = current_client().await?;
    let room = joined_room(&client, room_id)?;
    let alias = alias.as_deref().map(parse_alias).transpose()?;
    change_canonical_alias(&room, alias).await
}

fn parse_alias(alias: &str) -> HubResult<OwnedRoomAliasId> {
    RoomAliasId::parse(alias.trim())
        .map_err(|error| HubError::invalid(format!("Invalid room address: {error}")))
}

/// Sends a state event through `send` once the power levels allow it, then
/// waits for sync to deliver it, so that reloading shows the change.
async fn send_state<F>(
    room: &Room,
    event_type: StateEventType,
    context: &str,
    send: F,
) -> HubResult<()>
where
    F: AsyncFnOnce(&Room) -> matrix_sdk::Result<()>,
{
    ensure_can_send_state(room, event_type.clone()).await?;
    let previous = current_state_event_id(room, event_type.clone()).await;
    let mut updates = room.subscribe_to_updates();
    send(room)
        .await
        .map_err(|error| HubError::sdk(context, &error))?;
    wait_for_replaced_state(room, &mut updates, event_type, previous.as_ref()).await;
    Ok(())
}

pub(in crate::client) async fn change_join_rule(room: &Room, rule: JoinRule) -> HubResult<()> {
    send_state(
        room,
        StateEventType::RoomJoinRules,
        "Failed to change the join rule",
        async |room| room.privacy_settings().update_join_rule(rule).await,
    )
    .await
}

pub(in crate::client) async fn change_history_visibility(
    room: &Room,
    visibility: HistoryVisibility,
) -> HubResult<()> {
    send_state(
        room,
        StateEventType::RoomHistoryVisibility,
        "Failed to change the history visibility",
        async |room| {
            room.privacy_settings()
                .update_room_history_visibility(visibility)
                .await
        },
    )
    .await
}

/// Waiting for sync is left to the SDK, which does it itself.
pub(in crate::client) async fn encrypt_room(room: &Room) -> HubResult<()> {
    ensure_can_send_state(room, StateEventType::RoomEncryption).await?;
    room.enable_encryption()
        .await
        .map_err(|error| HubError::sdk("Failed to enable encryption", &error))
}

/// Homeservers let whoever may set the main address publish the room.
pub(in crate::client) async fn publish_in_directory(room: &Room, published: bool) -> HubResult<()> {
    ensure_can_send_state(room, StateEventType::RoomCanonicalAlias).await?;
    let visibility = if published {
        Visibility::Public
    } else {
        Visibility::Private
    };
    room.privacy_settings()
        .update_room_visibility(visibility)
        .await
        .map_err(|error| HubError::sdk("Failed to change the directory visibility", &error))
}

/// Homeservers let any member add an address, so only the homeserver
/// decides. A room without a main address gets the new one as its main
/// address when the user may set it, so that the address shows up wherever
/// the room is shown; failing that leaves the address added.
pub(in crate::client) async fn add_alias(
    client: &Client,
    room: &Room,
    localpart: &str,
) -> HubResult<AddedRoomAliasData> {
    let localpart = localpart.trim().trim_start_matches('#');
    if localpart.is_empty() || localpart.contains(|c: char| c == ':' || c.is_whitespace()) {
        return Err(HubError::invalid(
            "A room address may not be empty or contain spaces or colons",
        ));
    }
    let server_name = own_user_id(client)?.server_name();
    let alias = parse_alias(&format!("#{localpart}:{server_name}"))?;
    let added = publish_alias(client, room, &alias)
        .await
        .map_err(|error| HubError::sdk("Failed to add the address", &error))?;
    let mut main_address_error = None;
    if added
        && room.canonical_alias().is_none()
        && ensure_can_send_state(room, StateEventType::RoomCanonicalAlias)
            .await
            .is_ok()
        && let Err(error) = change_canonical_alias(room, Some(alias.clone())).await
    {
        eprintln!("meteor: making the new address the main one failed: {error}");
        main_address_error = Some(error.code);
    }
    Ok(AddedRoomAliasData {
        alias: alias.to_string(),
        added,
        main_address_error,
    })
}

/// Resolves to `false` when the address belongs to another room. One that
/// already leads to this room counts as added, so that adding it again
/// after an interrupted attempt does not call it taken.
async fn publish_alias(
    client: &Client,
    room: &Room,
    alias: &RoomAliasId,
) -> Result<bool, matrix_sdk::HttpError> {
    match client.resolve_room_alias(alias).await {
        Ok(resolved) => return Ok(resolved.room_id == room.room_id()),
        Err(error) if error.client_api_error_kind() == Some(&ErrorKind::NotFound) => {}
        Err(error) => return Err(error),
    }
    client.create_room_alias(alias, room.room_id()).await?;
    Ok(true)
}

/// The room's own record of its addresses drops the alias first, so that it
/// never names one that no longer leads anywhere; that needs the power to
/// set the main address. Deleting the address itself is up to the
/// homeserver, which also lets the user who created it delete it. An
/// address the homeserver no longer knows is already gone.
pub(in crate::client) async fn remove_alias(room: &Room, alias: &RoomAliasId) -> HubResult<()> {
    let canonical = room.canonical_alias();
    let alt_aliases = room.alt_aliases();
    if canonical.as_deref() == Some(alias) || alt_aliases.iter().any(|alt| alt == alias) {
        let canonical = canonical.filter(|canonical| canonical != alias);
        let alt_aliases = alt_aliases.into_iter().filter(|alt| alt != alias).collect();
        update_canonical_alias(room, canonical, alt_aliases).await?;
    }
    match room.client().remove_room_alias(alias).await {
        Ok(()) => Ok(()),
        Err(error) if error.client_api_error_kind() == Some(&ErrorKind::NotFound) => Ok(()),
        Err(error) => Err(HubError::sdk("Failed to remove the address", &error)),
    }
}

pub(in crate::client) async fn change_canonical_alias(
    room: &Room,
    alias: Option<OwnedRoomAliasId>,
) -> HubResult<()> {
    let alt_aliases = room
        .alt_aliases()
        .into_iter()
        .filter(|alt| Some(alt) != alias.as_ref())
        .collect();
    update_canonical_alias(room, alias, alt_aliases).await
}

async fn update_canonical_alias(
    room: &Room,
    alias: Option<OwnedRoomAliasId>,
    alt_aliases: Vec<OwnedRoomAliasId>,
) -> HubResult<()> {
    send_state(
        room,
        StateEventType::RoomCanonicalAlias,
        "Failed to change the main address",
        async |room| {
            room.privacy_settings()
                .update_canonical_alias(alias, alt_aliases)
                .await
        },
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::{
        add_alias, change_canonical_alias, change_history_visibility, change_join_rule,
        encrypt_room, history_visibility_data, join_rule, join_rule_data, publish_in_directory,
        remove_alias, room_security_permissions, security_settings,
    };
    use crate::client::testing::homeserver::{
        OWN_USER_ID, Requests, Route, routed_client_with_state,
    };
    use crate::dto::{HistoryVisibilityData, JoinRuleData, RoomSecurityPermissionsData};
    use crate::error::{ErrorCode, HubError};
    use matrix_sdk::{
        Client, Room,
        ruma::{
            events::room::{
                history_visibility::HistoryVisibility,
                join_rules::JoinRule,
                power_levels::{RoomPowerLevels, RoomPowerLevelsEventContent},
            },
            owned_room_alias_id, owned_room_id, owned_user_id,
            room_version_rules::AuthorizationRules,
        },
    };
    use serde_json::{Value, json};

    const ROOM: &str = "!security:localhost";

    fn state_event(event_type: &str, content: Value) -> Value {
        json!({
            "type": event_type,
            "state_key": "",
            "sender": OWN_USER_ID,
            "event_id": format!("${event_type}"),
            "origin_server_ts": 3,
            "content": content,
        })
    }

    fn power_levels_event(own_level: i64) -> Value {
        state_event(
            "m.room.power_levels",
            json!({ "users": { OWN_USER_ID: own_level } }),
        )
    }

    /// The homeserver answers the directory and alias requests with `routes`
    /// first, then lists `!security:localhost` as unpublished with no
    /// addresses.
    async fn security_room(
        state: Vec<Value>,
        routes: impl Fn(&str) -> Option<Route> + Send + Sync + 'static,
    ) -> (Client, Room, Requests) {
        let requests = Requests::default();
        let client = routed_client_with_state(ROOM, state, requests.clone(), move |line| {
            routes(line).or_else(|| {
                if line.starts_with("GET") && line.contains("/directory/list/room/") {
                    Some(Route::ok(json!({ "visibility": "private" })))
                } else if line.starts_with("GET") && line.ends_with("/aliases HTTP/1.1") {
                    Some(Route::ok(json!({ "aliases": [] })))
                } else if (line.starts_with("PUT") && line.contains("/directory/"))
                    || (line.starts_with("DELETE") && line.contains("/directory/room/"))
                {
                    Some(Route::ok(json!({})))
                } else {
                    None
                }
            })
        })
        .await;
        let Some(room) = client.get_room(&owned_room_id!("!security:localhost")) else {
            panic!("{ROOM} was not synced");
        };
        (client, room, requests)
    }

    /// Requests about the room or the directory, leaving out the encryption
    /// setup a fresh client does on its own.
    fn security_requests(requests: &Requests) -> Vec<String> {
        requests
            .beyond_sync()
            .into_iter()
            .filter(|line| !line.starts_with("GET") && !line.contains("/keys/"))
            .collect()
    }

    fn expect_error<T>(result: Result<T, HubError>) -> HubError {
        match result {
            Ok(_) => panic!("the change should have failed"),
            Err(error) => error,
        }
    }

    #[test]
    fn permissions_follow_each_state_event_level() {
        let user = owned_user_id!("@user:localhost");
        let content = match serde_json::from_value::<RoomPowerLevelsEventContent>(json!({
            "users": { "@user:localhost": 50 },
            "events": {
                "m.room.join_rules": 50,
                "m.room.history_visibility": 100,
                "m.room.encryption": 100,
                "m.room.canonical_alias": 50,
            },
        })) {
            Ok(content) => content,
            Err(error) => panic!("invalid power levels: {error}"),
        };
        let levels = RoomPowerLevels::new(content.into(), &AuthorizationRules::V10, []);
        assert_eq!(
            room_security_permissions(&levels, &user),
            RoomSecurityPermissionsData {
                can_change_join_rule: true,
                can_change_history_visibility: false,
                can_enable_encryption: false,
                can_change_main_address: true,
            }
        );
    }

    #[test]
    fn restricted_rules_need_a_space() {
        let error = expect_error(join_rule(JoinRuleData::Restricted, &[]));
        assert_eq!(error.code, ErrorCode::Invalid);
        let error = expect_error(join_rule(JoinRuleData::Other, &[]));
        assert_eq!(error.code, ErrorCode::Invalid);
        assert!(matches!(
            join_rule(JoinRuleData::Public, &[]),
            Ok(JoinRule::Public)
        ));
    }

    #[tokio::test]
    async fn settings_read_the_synced_state_and_the_directory() -> Result<(), HubError> {
        let state = vec![
            power_levels_event(100),
            state_event(
                "m.room.join_rules",
                json!({
                    "join_rule": "restricted",
                    "allow": [{ "type": "m.room_membership", "room_id": "!space:localhost" }],
                }),
            ),
            state_event(
                "m.room.history_visibility",
                json!({ "history_visibility": "joined" }),
            ),
            state_event(
                "m.room.canonical_alias",
                json!({ "alias": "#main:localhost", "alt_aliases": ["#alt:localhost"] }),
            ),
        ];
        let (client, room, _) = security_room(state, |line| {
            if line.starts_with("GET") && line.contains("/directory/list/room/") {
                Some(Route::ok(json!({ "visibility": "public" })))
            } else if line.starts_with("GET") && line.ends_with("/aliases HTTP/1.1") {
                Some(Route::ok(
                    json!({ "aliases": ["#main:localhost", "#other:localhost"] }),
                ))
            } else {
                None
            }
        })
        .await;

        let settings = security_settings(&client, &room).await?;
        assert_eq!(settings.join_rule, JoinRuleData::Restricted);
        assert_eq!(settings.allowed_space_ids, ["!space:localhost"]);
        assert!(settings.supports_restricted);
        assert_eq!(settings.history_visibility, HistoryVisibilityData::Joined);
        assert_eq!(settings.is_encrypted, Some(false));
        assert_eq!(settings.is_published_in_directory, Some(true));
        assert_eq!(settings.canonical_alias.as_deref(), Some("#main:localhost"));
        assert_eq!(settings.alt_aliases, ["#alt:localhost"]);
        assert_eq!(
            settings.local_aliases,
            Some(vec![
                "#main:localhost".to_owned(),
                "#other:localhost".to_owned()
            ])
        );
        assert_eq!(settings.alias_server_name, "localhost");
        assert!(settings.permissions.can_change_main_address);
        Ok(())
    }

    #[tokio::test]
    async fn an_unreachable_directory_leaves_the_rest_readable() -> Result<(), HubError> {
        let (client, room, _) = security_room(vec![power_levels_event(0)], |line| {
            (line.contains("/directory/") || line.contains("/aliases")).then(|| Route {
                status: "403 Forbidden",
                body: json!({ "errcode": "M_FORBIDDEN", "error": "not for you" }).to_string(),
                delay: std::time::Duration::ZERO,
            })
        })
        .await;

        let settings = security_settings(&client, &room).await?;
        assert_eq!(settings.is_published_in_directory, None);
        assert_eq!(settings.local_aliases, None);
        assert_eq!(settings.join_rule, JoinRuleData::Invite);
        assert_eq!(settings.history_visibility, HistoryVisibilityData::Shared);
        assert!(!settings.permissions.can_change_join_rule);
        Ok(())
    }

    #[test]
    fn values_a_server_made_up_map_to_known_variants() -> Result<(), serde_json::Error> {
        let join_rule: JoinRule = serde_json::from_value(json!({"join_rule": "org.example.new"}))?;

        assert_eq!(join_rule_data(Some(&join_rule)), JoinRuleData::Other);
        assert_eq!(
            history_visibility_data(&HistoryVisibility::from("org.example.new")),
            HistoryVisibilityData::Shared
        );
        Ok(())
    }

    #[tokio::test]
    async fn join_rules_and_history_visibility_are_sent_as_state() -> Result<(), HubError> {
        let (_client, room, requests) =
            security_room(vec![power_levels_event(100)], |_| None).await;

        change_join_rule(
            &room,
            join_rule(JoinRuleData::Restricted, &["!space:localhost".to_owned()])?,
        )
        .await?;
        assert_eq!(
            requests.json_body("/state/m.room.join_rules"),
            Some(json!({
                "join_rule": "restricted",
                "allow": [{ "type": "m.room_membership", "room_id": "!space:localhost" }],
            }))
        );

        change_history_visibility(&room, HistoryVisibility::Joined).await?;
        assert_eq!(
            requests.json_body("/state/m.room.history_visibility"),
            Some(json!({ "history_visibility": "joined" }))
        );
        Ok(())
    }

    #[tokio::test]
    async fn changes_beyond_the_power_level_are_refused_before_any_request() {
        let state = vec![
            power_levels_event(0),
            state_event(
                "m.room.canonical_alias",
                json!({ "alias": "#main:localhost", "alt_aliases": ["#alt:localhost"] }),
            ),
        ];
        let (_client, room, requests) = security_room(state, |_| None).await;

        for result in [
            change_join_rule(&room, JoinRule::Public).await,
            change_history_visibility(&room, HistoryVisibility::Joined).await,
            encrypt_room(&room).await,
            publish_in_directory(&room, true).await,
            remove_alias(&room, &owned_room_alias_id!("#main:localhost")).await,
            remove_alias(&room, &owned_room_alias_id!("#alt:localhost")).await,
            change_canonical_alias(&room, None).await,
        ] {
            assert_eq!(expect_error(result).code, ErrorCode::Forbidden);
        }

        assert!(security_requests(&requests).is_empty());
    }

    #[tokio::test]
    async fn members_add_and_remove_addresses_the_room_does_not_name() -> Result<(), HubError> {
        let (client, room, requests) = security_room(vec![power_levels_event(0)], |_| None).await;

        let added = add_alias(&client, &room, "mine").await?;
        assert!(added.added);
        assert_eq!(added.alias, "#mine:localhost");
        assert_eq!(added.main_address_error, None);
        assert_eq!(
            requests.json_body("PUT /_matrix/client/v3/directory/room/%23mine:localhost"),
            Some(json!({ "room_id": ROOM }))
        );

        remove_alias(&room, &owned_room_alias_id!("#mine:localhost")).await?;
        let lines = security_requests(&requests);
        assert!(
            lines
                .iter()
                .any(|line| line.starts_with("DELETE") && line.contains("%23mine:localhost")),
            "the address should be deleted: {lines:?}"
        );
        assert!(
            !lines.iter().any(|line| line.contains("/state/")),
            "a member may not set the main address: {lines:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn removing_an_address_reports_whether_the_homeserver_deleted_it() -> Result<(), HubError>
    {
        let (_client, room, requests) = security_room(vec![power_levels_event(0)], |line| {
            if !line.starts_with("DELETE") {
                None
            } else if line.contains("%23gone:localhost") {
                Some(Route {
                    status: "404 Not Found",
                    body: json!({ "errcode": "M_NOT_FOUND", "error": "no such alias" }).to_string(),
                    delay: std::time::Duration::ZERO,
                })
            } else if line.contains("%23others:localhost") {
                Some(Route {
                    status: "403 Forbidden",
                    body: json!({ "errcode": "M_FORBIDDEN", "error": "not yours" }).to_string(),
                    delay: std::time::Duration::ZERO,
                })
            } else {
                Some(Route {
                    status: "400 Bad Request",
                    body: json!({ "errcode": "M_UNKNOWN", "error": "cannot" }).to_string(),
                    delay: std::time::Duration::ZERO,
                })
            }
        })
        .await;

        remove_alias(&room, &owned_room_alias_id!("#gone:localhost")).await?;
        let error =
            expect_error(remove_alias(&room, &owned_room_alias_id!("#others:localhost")).await);
        assert_eq!(error.code, ErrorCode::Forbidden);
        let error =
            expect_error(remove_alias(&room, &owned_room_alias_id!("#flaky:localhost")).await);
        assert_eq!(error.code, ErrorCode::Invalid);
        assert_eq!(
            security_requests(&requests)
                .iter()
                .filter(|line| line.starts_with("DELETE"))
                .count(),
            3,
            "every removal should reach the homeserver, not stop at resolving the address"
        );
        Ok(())
    }

    #[tokio::test]
    async fn a_failed_main_address_leaves_the_new_address_added() -> Result<(), HubError> {
        let (client, room, requests) = security_room(vec![power_levels_event(100)], |line| {
            (line.starts_with("PUT") && line.contains("/state/m.room.canonical_alias")).then(|| {
                Route {
                    status: "403 Forbidden",
                    body: json!({ "errcode": "M_FORBIDDEN", "error": "demoted" }).to_string(),
                    delay: std::time::Duration::ZERO,
                }
            })
        })
        .await;

        let added = add_alias(&client, &room, "planning").await?;
        assert!(added.added);
        assert_eq!(added.main_address_error, Some(ErrorCode::Forbidden));
        assert!(
            requests
                .json_body("PUT /_matrix/client/v3/directory/room/%23planning:localhost")
                .is_some()
        );
        Ok(())
    }

    #[tokio::test]
    async fn an_address_already_leading_here_counts_as_added() -> Result<(), HubError> {
        let (client, room, requests) = security_room(vec![power_levels_event(0)], |line| {
            (line.starts_with("GET") && line.contains("/directory/room/"))
                .then(|| Route::ok(json!({ "room_id": ROOM, "servers": ["localhost"] })))
        })
        .await;

        let added = add_alias(&client, &room, "again").await?;
        assert!(added.added);
        assert!(security_requests(&requests).is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn encryption_unconfirmed_by_sync_is_asked_from_the_homeserver() -> Result<(), HubError> {
        let (client, room, requests) = security_room(vec![power_levels_event(100)], |line| {
            (line.starts_with("GET") && line.contains("/state/m.room.encryption"))
                .then(|| Route::ok(json!({ "algorithm": "m.megolm.v1.aes-sha2" })))
        })
        .await;
        // As after enabling encryption when sync did not deliver the event
        // in time.
        assert!(room.encryption_state().is_unknown());

        let settings = security_settings(&client, &room).await?;
        assert_eq!(settings.is_encrypted, Some(true));
        assert!(
            requests
                .beyond_sync()
                .iter()
                .any(|line| line.starts_with("GET") && line.contains("/state/m.room.encryption"))
        );
        Ok(())
    }

    #[tokio::test]
    async fn unconfirmed_encryption_stays_unknown_when_the_homeserver_cannot_tell()
    -> Result<(), HubError> {
        let (client, room, _) = security_room(vec![power_levels_event(100)], |line| {
            (line.starts_with("GET") && line.contains("/state/m.room.encryption")).then(|| Route {
                status: "403 Forbidden",
                body: json!({ "errcode": "M_FORBIDDEN", "error": "not now" }).to_string(),
                delay: std::time::Duration::ZERO,
            })
        })
        .await;
        assert!(room.encryption_state().is_unknown());

        let settings = security_settings(&client, &room).await?;
        assert_eq!(settings.is_encrypted, None);
        Ok(())
    }

    #[tokio::test]
    async fn encryption_is_enabled_with_megolm() -> Result<(), HubError> {
        let (_client, room, requests) =
            security_room(vec![power_levels_event(100)], |_| None).await;
        encrypt_room(&room).await?;
        assert_eq!(
            requests
                .json_body("/state/m.room.encryption")
                .and_then(|body| body.get("algorithm").cloned()),
            Some(json!("m.megolm.v1.aes-sha2"))
        );
        Ok(())
    }

    #[tokio::test]
    async fn publishing_sets_the_directory_visibility() -> Result<(), HubError> {
        let (_client, room, requests) =
            security_room(vec![power_levels_event(100)], |_| None).await;
        publish_in_directory(&room, true).await?;
        assert_eq!(
            requests.json_body("/directory/list/room/"),
            Some(json!({ "visibility": "public" }))
        );
        publish_in_directory(&room, false).await?;
        assert_eq!(
            requests.json_body("/directory/list/room/"),
            Some(json!({ "visibility": "private" }))
        );
        Ok(())
    }

    #[tokio::test]
    async fn the_first_address_becomes_the_main_one() -> Result<(), HubError> {
        let (client, room, requests) = security_room(vec![power_levels_event(100)], |_| None).await;

        let added = add_alias(&client, &room, " #planning ").await?;
        assert!(added.added);
        assert_eq!(
            requests.json_body("PUT /_matrix/client/v3/directory/room/%23planning:localhost"),
            Some(json!({ "room_id": ROOM }))
        );
        assert_eq!(
            requests.json_body("/state/m.room.canonical_alias"),
            Some(json!({ "alias": "#planning:localhost" }))
        );
        Ok(())
    }

    #[tokio::test]
    async fn a_taken_address_is_reported_without_claiming_it() -> Result<(), HubError> {
        let (client, room, requests) = security_room(vec![power_levels_event(100)], |line| {
            (line.starts_with("GET") && line.contains("/directory/room/")).then(|| {
                Route::ok(json!({ "room_id": "!elsewhere:localhost", "servers": ["localhost"] }))
            })
        })
        .await;

        let added = add_alias(&client, &room, "taken").await?;
        assert!(!added.added);
        assert!(security_requests(&requests).is_empty());

        let error = expect_error(add_alias(&client, &room, "no spaces allowed").await);
        assert_eq!(error.code, ErrorCode::Invalid);
        Ok(())
    }

    #[tokio::test]
    async fn removing_the_main_address_clears_it_before_deleting_it() -> Result<(), HubError> {
        let state = vec![
            power_levels_event(100),
            state_event(
                "m.room.canonical_alias",
                json!({ "alias": "#main:localhost", "alt_aliases": ["#alt:localhost"] }),
            ),
        ];
        let (_client, room, requests) = security_room(state, |line| {
            (line.starts_with("GET") && line.contains("/directory/room/"))
                .then(|| Route::ok(json!({ "room_id": ROOM, "servers": ["localhost"] })))
        })
        .await;

        remove_alias(&room, &owned_room_alias_id!("#main:localhost")).await?;
        assert_eq!(
            requests.json_body("/state/m.room.canonical_alias"),
            Some(json!({ "alt_aliases": ["#alt:localhost"] }))
        );
        let lines = security_requests(&requests);
        let state = lines
            .iter()
            .position(|line| line.contains("/state/m.room.canonical_alias"));
        let delete = lines
            .iter()
            .position(|line| line.starts_with("DELETE") && line.contains("/directory/room/"));
        assert!(
            state
                .zip(delete)
                .is_some_and(|(state, delete)| state < delete),
            "the main address should be cleared before it is deleted: {lines:?}"
        );
        Ok(())
    }

    #[tokio::test]
    async fn a_new_main_address_leaves_the_alternatives() -> Result<(), HubError> {
        let state = vec![
            power_levels_event(100),
            state_event(
                "m.room.canonical_alias",
                json!({ "alias": "#main:localhost", "alt_aliases": ["#alt:localhost", "#next:localhost"] }),
            ),
        ];
        let (_client, room, requests) = security_room(state, |_| None).await;
        change_canonical_alias(&room, Some(owned_room_alias_id!("#next:localhost"))).await?;
        assert_eq!(
            requests.json_body("/state/m.room.canonical_alias"),
            Some(json!({ "alias": "#next:localhost", "alt_aliases": ["#alt:localhost"] }))
        );
        Ok(())
    }
}
