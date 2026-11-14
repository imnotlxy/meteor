//! A room's details and settings: its profile, the user's name in it, who may
//! join and read it, its addresses, typing notices and upgrades. A change the
//! server took is in the store when the command returns, so reloading the page
//! shows it without waiting for sync.

use super::rooms_membership::finish_join;
use super::support::{
    StepError, avatar_mime, joined_room, known_membership, members_failure, own_user, parse_room,
    send_state, session_of, store_failure, upload_avatar, while_running,
};
use crate::accounts::{Account, AccountEvent};
use crate::rooms::{RoomAddresses, RoomDetails, stored_encryption};
use crate::runtime::{Session, settle_room_encryption};
use futures_util::future::join3;
use meteor_dto::{
    AddedRoomAliasData, ErrorCode, HistoryVisibilityData, HubError, JoinRuleData, RoomDetailsData,
    RoomSecuritySettingsData, RoomUpgradeOfferData,
};
use meteor_net::SendOptions;
use meteor_rules::text::trimmed_non_empty;
use meteor_store::RoomEncryption;
use ruma::{
    OwnedRoomAliasId, OwnedRoomId, OwnedRoomOrAliasId, RoomAliasId, RoomId, RoomVersionId,
    api::client::{
        alias::{create_alias, delete_alias, get_alias},
        directory::{get_room_visibility, set_room_visibility},
        discovery::get_capabilities::{
            self,
            v3::{RoomVersionStability, RoomVersionsCapability},
        },
        membership::join_room_by_id_or_alias,
        profile::{DisplayName, get_profile},
        room::{Visibility, aliases, upgrade_room},
        typing::create_typing_event::{
            self,
            v3::{Typing, TypingInfo},
        },
    },
    api::error::ErrorKind,
    events::{
        StateEventType,
        room::{
            avatar::{ImageInfo, RoomAvatarEventContent},
            canonical_alias::RoomCanonicalAliasEventContent,
            encryption::RoomEncryptionEventContent,
            history_visibility::{HistoryVisibility, RoomHistoryVisibilityEventContent},
            join_rules::{AllowRule, JoinRule, Restricted, RoomJoinRulesEventContent},
            name::RoomNameEventContent,
            topic::RoomTopicEventContent,
        },
    },
};
use serde::Serialize;
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    sync::{Arc, Mutex, MutexGuard, PoisonError},
    time::Duration,
};

/// How long other clients show the user as typing after one notice. Dart
/// renews it at a shorter interval while the user keeps typing, so a lost
/// "stopped" notice ends soon.
const TYPING_TIMEOUT: Duration = Duration::from_secs(8);

async fn ensure_can_send_state(
    session: &Session,
    room_id: &RoomId,
    event_type: StateEventType,
) -> Result<(), HubError> {
    let allowed = session.rooms.may_send_state(room_id, event_type.clone());
    if allowed.await.map_err(store_failure)? {
        return Ok(());
    }
    Err(HubError::new(
        ErrorCode::Forbidden,
        format!("Your power level does not allow sending {event_type} in this room"),
    ))
}

/// Sends the room's state event of `event_type`, once the power levels allow
/// it.
async fn change_state(
    session: &Session,
    room_id: &RoomId,
    event_type: StateEventType,
    content: &impl Serialize,
    failure: &str,
) -> Result<(), HubError> {
    ensure_can_send_state(session, room_id, event_type.clone()).await?;
    let content =
        serde_json::to_value(content).map_err(|error| StepError::from(error).to_hub(failure))?;
    send_state(session, room_id, event_type, "", content)
        .await
        .map(|_| ())
        .map_err(|error| error.to_hub(failure))
}

async fn global_display_name(session: &Session) -> Result<Option<String>, HubError> {
    let request = get_profile::v3::Request::new(own_user(session)?);
    match session.send_until_answered(request).await {
        Ok(profile) => Ok(profile.get_static::<DisplayName>().ok().flatten()),
        Err(error) if matches!(error.api_kind(), Some(ErrorKind::NotFound)) => Ok(None),
        Err(error) => Err(error.to_hub("Failed to load account display name")),
    }
}

/// The room versions the homeserver has. They change with the server's
/// software at most, so one answer serves the whole session, and the one thing
/// that goes by them for real, an upgrade, asks again first.
#[derive(Default)]
pub struct RoomVersions {
    known: Mutex<Option<RoomVersionsCapability>>,
    /// One question at a time, so that those arriving together share its answer.
    asking: tokio::sync::Mutex<()>,
    /// What shows the offer of these rooms is told once the answer is here.
    /// Not empty means the question is on its way.
    waiting: Mutex<BTreeSet<OwnedRoomId>>,
}

impl RoomVersions {
    fn known(&self) -> Option<RoomVersionsCapability> {
        self.known
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    fn waiting(&self) -> MutexGuard<'_, BTreeSet<OwnedRoomId>> {
        self.waiting.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

async fn ask_room_versions(session: &Session) -> Option<RoomVersionsCapability> {
    let request = get_capabilities::v3::Request::new();
    let versions = match session.net.send(request).await {
        Ok(response) => response.capabilities.room_versions,
        Err(error) => {
            eprintln!("meteor: asking which room versions the server has failed: {error}");
            return None;
        }
    };
    let mut known = session
        .room_versions
        .known
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    *known = Some(versions.clone());
    Some(versions)
}

/// The room version the server gives new rooms, asked once per session.
pub(super) async fn default_room_version(session: &Session) -> Option<RoomVersionId> {
    let _asking = session.room_versions.asking.lock().await;
    let known = match session.room_versions.known() {
        Some(known) => Some(known),
        None => ask_room_versions(session).await,
    };
    known.map(|versions| versions.default)
}

async fn fresh_room_versions(session: &Session) -> Option<RoomVersionsCapability> {
    let _asking = session.room_versions.asking.lock().await;
    ask_room_versions(session).await
}

/// Tells the room's page once its offer can show, without holding the page
/// up: a question already on its way takes this room along.
fn fetch_room_versions_for(account: &Arc<Account>, session: &Arc<Session>, room_id: &RoomId) {
    let mut waiting = session.room_versions.waiting();
    let is_on_its_way = !waiting.is_empty();
    waiting.insert(room_id.to_owned());
    drop(waiting);
    if is_on_its_way {
        return;
    }
    let (account_for_task, session) = (account.clone(), session.clone());
    account.tasks().spawn(async move {
        let asking = session.room_versions.asking.lock().await;
        let known = match session.room_versions.known() {
            Some(known) => Some(known),
            None => ask_room_versions(&session).await,
        };
        drop(asking);
        let rooms = std::mem::take(&mut *session.room_versions.waiting());
        if known.is_some() {
            for room_id in rooms {
                account_for_task.emit(AccountEvent::RoomDetailsChanged(room_id.to_string()));
            }
        }
    });
}

pub async fn room_details(
    account: &Arc<Account>,
    room_id: &str,
) -> Result<RoomDetailsData, HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let details = session.rooms.room_details(room_id.clone()).await;
    let details = details
        .map_err(store_failure)?
        .ok_or_else(|| HubError::not_found(format!("Room {room_id} is not known")))?;
    let known_versions = session.room_versions.known();
    if details.upgradable_version.is_some() && known_versions.is_none() {
        fetch_room_versions_for(account, &session, &room_id);
    }
    let upgrade = known_versions.and_then(|versions| upgrade_offer(&details, &versions));
    let display_name = while_running(account, global_display_name(&session)).await?;
    Ok(details_data(details, display_name?, upgrade))
}

fn details_data(
    details: RoomDetails,
    my_global_display_name: Option<String>,
    upgrade: Option<RoomUpgradeOfferData>,
) -> RoomDetailsData {
    let summary = details.summary;
    RoomDetailsData {
        id: summary.id,
        name: summary.name,
        explicit_name: details.explicit_name,
        canonical_alias: details.canonical_alias.map(|alias| alias.to_string()),
        topic: details.topic,
        avatar_url: summary.avatar_url,
        room_avatar_url: details.room_avatar_url,
        is_encrypted: details.is_encrypted,
        is_direct: summary.is_direct,
        direct_partner: summary.direct_partner,
        joined_members_count: details.joined_members_count,
        my_room_nickname: details.my_room_nickname,
        my_global_display_name,
        notification_mode: summary.notification_mode,
        profile_permissions: details.profile_permissions,
        upgrade,
    }
}

/// The room's version and the one to upgrade it to, when the user may upgrade
/// it and the server recommends a newer version. A server that does not say
/// offers nothing.
fn upgrade_offer(
    details: &RoomDetails,
    versions: &RoomVersionsCapability,
) -> Option<RoomUpgradeOfferData> {
    let current = details.upgradable_version.as_ref()?;
    let target = upgrade_target(current, versions)?;
    Some(RoomUpgradeOfferData {
        current_version: current.to_string(),
        target_version: target.to_string(),
    })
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

/// Sets the user's `displayname` in this room's `m.room.member` state, the
/// same mechanism Element exposes as `/myroomnick`. `None` goes back to the
/// account-wide display name.
pub async fn set_my_room_nickname(
    account: &Account,
    room_id: &str,
    nickname: Option<String>,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    while_running(account, write_nickname(&session, &room_id, nickname)).await?
}

async fn write_nickname(
    session: &Session,
    room_id: &RoomId,
    nickname: Option<String>,
) -> Result<(), HubError> {
    let failure = "Failed to update nickname";
    let nickname = match trimmed_non_empty(nickname) {
        Some(nickname) => Some(nickname),
        None => global_display_name(session).await?,
    };
    let stored = session.rooms.own_member_content(room_id.to_owned()).await;
    let mut content = stored
        .map_err(store_failure)?
        .unwrap_or_else(|| json!({"membership": "join"}));
    if content["membership"] != "join" {
        return Err(HubError::new(
            ErrorCode::Forbidden,
            format!("Not joined to room {room_id}"),
        ));
    }
    content["displayname"] = nickname.map_or(Value::Null, Value::String);
    if content["displayname"].is_null()
        && let Some(fields) = content.as_object_mut()
    {
        fields.remove("displayname");
    }
    let own_user = own_user(session)?;
    send_state(
        session,
        room_id,
        StateEventType::RoomMember,
        own_user.as_str(),
        content,
    )
    .await
    .map(|_| ())
    .map_err(|error| error.to_hub(failure))
}

/// An empty name removes the room's own name, so clients fall back to one
/// computed from its members, as Element does.
pub async fn set_room_name(account: &Account, room_id: &str, name: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let content = RoomNameEventContent::new(name.trim().to_owned());
    let event_type = StateEventType::RoomName;
    let changed = change_state(
        &session,
        &room_id,
        event_type,
        &content,
        "Failed to rename room",
    );
    while_running(account, changed).await?
}

/// An empty topic is how the spec removes one.
pub async fn set_room_topic(
    account: &Account,
    room_id: &str,
    topic: Option<&str>,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let topic = topic.map(str::trim).unwrap_or_default().to_owned();
    let content = RoomTopicEventContent::new(topic);
    let event_type = StateEventType::RoomTopic;
    let failure = "Failed to change room topic";
    let changed = change_state(&session, &room_id, event_type, &content, failure);
    while_running(account, changed).await?
}

/// A room's avatar at about `width` by `height`, or `None` if it has none.
pub async fn room_avatar(
    account: &Account,
    room_id: &str,
    avatar_url: &str,
    width: u32,
    height: u32,
) -> Result<Option<Vec<u8>>, HubError> {
    let session = session_of(account)?;
    session.known_room(room_id).await?;
    let image = session.media.avatar_image(avatar_url, width, height);
    while_running(account, image).await?
}

pub async fn set_room_avatar(
    account: &Account,
    room_id: &str,
    content_type: Option<&str>,
    data: Vec<u8>,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    if data.is_empty() {
        return Err(HubError::invalid("Selected avatar is empty"));
    }
    let mime = avatar_mime(content_type)?;
    while_running(account, async {
        let failure = "Failed to change room avatar";
        // Checked before uploading, so a refused change leaves no orphaned media.
        ensure_can_send_state(&session, &room_id, StateEventType::RoomAvatar).await?;
        let mut info = ImageInfo::new();
        info.size = u32::try_from(data.len()).ok().map(Into::into);
        info.mimetype = Some(mime.to_string());
        let url = upload_avatar(&session, content_type, data, failure).await?;
        let mut content = RoomAvatarEventContent::new();
        content.url = Some(url);
        content.info = Some(Box::new(info));
        let event_type = StateEventType::RoomAvatar;
        change_state(&session, &room_id, event_type, &content, failure).await
    })
    .await?
}

pub async fn remove_room_avatar(account: &Account, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let content = RoomAvatarEventContent::new();
    let event_type = StateEventType::RoomAvatar;
    let failure = "Failed to remove room avatar";
    let changed = change_state(&session, &room_id, event_type, &content, failure);
    while_running(account, changed).await?
}

pub async fn room_security_settings(
    account: &Account,
    room_id: &str,
) -> Result<RoomSecuritySettingsData, HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let security = session.rooms.room_security(room_id.clone()).await;
    let security = security
        .map_err(store_failure)?
        .ok_or_else(|| HubError::not_found(format!("Room {room_id} is not known")))?;
    let (is_published_in_directory, local_aliases, is_encrypted) = while_running(
        account,
        join3(
            directory_visibility(&session, &room_id),
            local_aliases(&session, &room_id),
            encryption(&session, &room_id, security.is_encrypted),
        ),
    )
    .await?;
    let join_rule = security.join_rule.as_ref();
    Ok(RoomSecuritySettingsData {
        join_rule: join_rule_data(join_rule),
        allowed_space_ids: allowed_room_ids(join_rule)
            .map(ToString::to_string)
            .collect(),
        supports_restricted: security.supports_restricted,
        history_visibility: history_visibility_data(&security.history_visibility),
        is_encrypted,
        is_published_in_directory,
        canonical_alias: security
            .addresses
            .canonical_alias
            .as_ref()
            .map(ToString::to_string),
        alt_aliases: security
            .addresses
            .alt_aliases
            .iter()
            .map(ToString::to_string)
            .collect(),
        local_aliases,
        alias_server_name: own_user(&session)?.server_name().to_string(),
        joined_spaces: security.joined_spaces,
        permissions: security.permissions,
    })
}

/// Whether the room is encrypted, asked of the server while the store
/// cannot tell yet, as right after joining. What would reveal the room's
/// content to the homeserver waits for this rather than take it for clear.
pub async fn room_encryption(account: &Account, room_id: &str) -> Result<bool, HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    match stored_room_encryption(&session, &room_id).await? {
        RoomEncryption::Encrypted => Ok(true),
        RoomEncryption::NotEncrypted => Ok(false),
        RoomEncryption::Unknown => while_running(
            account,
            settle_room_encryption(&session, &room_id, SendOptions::default()),
        )
        .await?
        .map_err(|error| members_failure(error, "Could not ask whether the room is encrypted")),
    }
}

/// What the store knows of the room's encryption; a room it has no row of
/// is not known to be either.
pub(super) async fn stored_room_encryption(
    session: &Session,
    room_id: &RoomId,
) -> Result<RoomEncryption, HubError> {
    let room_id = room_id.to_owned();
    session
        .store
        .read(move |tx| match tx.room(&room_id)? {
            Some(room) => stored_encryption(tx, &room),
            None => Ok(RoomEncryption::Unknown),
        })
        .await
        .map_err(store_failure)
}

/// Right after joining the room's state may not have come yet. Reading that
/// as unencrypted would offer to enable encryption, so the server is asked.
async fn encryption(session: &Session, room_id: &RoomId, stored: Option<bool>) -> Option<bool> {
    if stored.is_some() {
        return stored;
    }
    match settle_room_encryption(session, room_id, SendOptions::default()).await {
        Ok(encrypted) => Some(encrypted),
        Err(error) => {
            eprintln!("meteor: confirming the room's encryption failed: {error}");
            None
        }
    }
}

/// Offline, or on a homeserver that refuses to tell, the page still shows
/// everything else.
async fn directory_visibility(session: &Session, room_id: &RoomId) -> Option<bool> {
    let request = get_room_visibility::v3::Request::new(room_id.to_owned());
    match session.net.send(request).await {
        Ok(response) => Some(response.visibility == Visibility::Public),
        Err(error) => {
            eprintln!("meteor: loading the room directory visibility failed: {error}");
            None
        }
    }
}

async fn local_aliases(session: &Session, room_id: &RoomId) -> Option<Vec<String>> {
    let request = aliases::v3::Request::new(room_id.to_owned());
    match session.net.send(request).await {
        Ok(response) => Some(response.aliases.iter().map(ToString::to_string).collect()),
        Err(error) => {
            eprintln!("meteor: loading the room's local addresses failed: {error}");
            None
        }
    }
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

fn join_rule(kind: JoinRuleData, allowed_space_ids: &[String]) -> Result<JoinRule, HubError> {
    let restricted = || -> Result<Restricted, HubError> {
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
            .collect::<Result<Vec<_>, _>>()?;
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
    account: &Account,
    room_id: &str,
    kind: JoinRuleData,
    allowed_space_ids: &[String],
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let content = RoomJoinRulesEventContent::new(join_rule(kind, allowed_space_ids)?);
    let event_type = StateEventType::RoomJoinRules;
    let failure = "Failed to change the join rule";
    let changed = change_state(&session, &room_id, event_type, &content, failure);
    while_running(account, changed).await?
}

pub async fn set_room_history_visibility(
    account: &Account,
    room_id: &str,
    visibility: HistoryVisibilityData,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let content = RoomHistoryVisibilityEventContent::new(history_visibility(visibility));
    let event_type = StateEventType::RoomHistoryVisibility;
    let failure = "Failed to change the history visibility";
    let changed = change_state(&session, &room_id, event_type, &content, failure);
    while_running(account, changed).await?
}

pub async fn enable_room_encryption(account: &Account, room_id: &str) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let content = RoomEncryptionEventContent::with_recommended_defaults();
    let event_type = StateEventType::RoomEncryption;
    let failure = "Failed to enable encryption";
    let changed = change_state(&session, &room_id, event_type, &content, failure);
    while_running(account, changed).await?
}

/// Homeservers let whoever may set the main address publish the room.
pub async fn set_room_directory_visibility(
    account: &Account,
    room_id: &str,
    published: bool,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    ensure_can_send_state(&session, &room_id, StateEventType::RoomCanonicalAlias).await?;
    let visibility = match published {
        true => Visibility::Public,
        false => Visibility::Private,
    };
    let request = set_room_visibility::v3::Request::new(room_id, visibility);
    session
        .send_waiting_out_limits(request)
        .await
        .map(|_| ())
        .map_err(|error| error.to_hub("Failed to change the directory visibility"))
}

fn parse_alias(alias: &str) -> Result<OwnedRoomAliasId, HubError> {
    RoomAliasId::parse(alias.trim())
        .map_err(|error| HubError::invalid(format!("Invalid room address: {error}")))
}

/// Homeservers let any member add an address, so only the homeserver decides.
/// A room without a main address gets the new one as its main address when the
/// user may set it, so that the address shows up wherever the room is shown;
/// failing that leaves the address added.
pub async fn add_room_alias(
    account: &Account,
    room_id: &str,
    localpart: &str,
) -> Result<AddedRoomAliasData, HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let localpart = localpart.trim().trim_start_matches('#');
    if localpart.is_empty() || localpart.contains(|c: char| c == ':' || c.is_whitespace()) {
        return Err(HubError::invalid(
            "A room address may not be empty or contain spaces or colons",
        ));
    }
    let server_name = own_user(&session)?.server_name().to_owned();
    let alias = parse_alias(&format!("#{localpart}:{server_name}"))?;
    while_running(account, async {
        let added = publish_alias(&session, &room_id, &alias).await?;
        let main_address_error = match added {
            true => make_main_if_none(&session, &room_id, &alias).await?,
            false => None,
        };
        Ok(AddedRoomAliasData {
            alias: alias.to_string(),
            added,
            main_address_error,
        })
    })
    .await?
}

async fn make_main_if_none(
    session: &Session,
    room_id: &RoomId,
    alias: &RoomAliasId,
) -> Result<Option<ErrorCode>, HubError> {
    let addresses = stored_addresses(session, room_id).await?;
    let event_type = StateEventType::RoomCanonicalAlias;
    let may_set = session.rooms.may_send_state(room_id, event_type);
    if addresses.canonical_alias.is_some() || !may_set.await.map_err(store_failure)? {
        return Ok(None);
    }
    let made_main = write_main_address(session, room_id, Some(alias.to_owned())).await;
    Ok(made_main.err().map(|error| {
        eprintln!("meteor: making the new address the main one failed: {error}");
        error.code
    }))
}

async fn stored_addresses(session: &Session, room_id: &RoomId) -> Result<RoomAddresses, HubError> {
    let addresses = session.rooms.addresses(room_id.to_owned()).await;
    addresses.map_err(store_failure)
}

/// `false` when the address belongs to another room. One that already leads to
/// this room counts as added, so that adding it again after an interrupted
/// attempt does not call it taken.
async fn publish_alias(
    session: &Session,
    room_id: &RoomId,
    alias: &RoomAliasId,
) -> Result<bool, HubError> {
    let failure = "Failed to add the address";
    let resolved = session
        .send_until_answered(get_alias::v3::Request::new(alias.to_owned()))
        .await;
    match resolved {
        Ok(resolved) => return Ok(resolved.room_id == room_id),
        Err(error) if matches!(error.api_kind(), Some(ErrorKind::NotFound)) => {}
        Err(error) => return Err(error.to_hub(failure)),
    }
    let request = create_alias::v3::Request::new(alias.to_owned(), room_id.to_owned());
    session
        .send_waiting_out_limits(request)
        .await
        .map_err(|error| error.to_hub(failure))?;
    Ok(true)
}

/// The room's own record of its addresses drops the alias first, so that it
/// never names one that no longer leads anywhere; that needs the power to set
/// the main address. Deleting the address itself is up to the homeserver,
/// which also lets the user who created it delete it. An address the homeserver
/// no longer knows is already gone.
pub async fn remove_room_alias(
    account: &Account,
    room_id: &str,
    alias: &str,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let alias = parse_alias(alias)?;
    while_running(account, async {
        let addresses = stored_addresses(&session, &room_id).await?;
        let is_recorded = addresses.canonical_alias.as_ref() == Some(&alias)
            || addresses.alt_aliases.contains(&alias);
        if is_recorded {
            let kept = RoomAddresses {
                canonical_alias: addresses.canonical_alias.filter(|main| *main != alias),
                alt_aliases: without(addresses.alt_aliases, &alias),
            };
            write_addresses(&session, &room_id, kept).await?;
        }
        match session
            .send_waiting_out_limits(delete_alias::v3::Request::new(alias.clone()))
            .await
        {
            Ok(_) => Ok(()),
            Err(error) if matches!(error.api_kind(), Some(ErrorKind::NotFound)) => Ok(()),
            Err(error) => Err(error.to_hub("Failed to remove the address")),
        }
    })
    .await?
}

fn without(aliases: Vec<OwnedRoomAliasId>, alias: &RoomAliasId) -> Vec<OwnedRoomAliasId> {
    aliases.into_iter().filter(|alt| alt != alias).collect()
}

pub async fn set_room_canonical_alias(
    account: &Account,
    room_id: &str,
    alias: Option<&str>,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let alias = alias.map(parse_alias).transpose()?;
    while_running(account, write_main_address(&session, &room_id, alias)).await?
}

async fn write_main_address(
    session: &Session,
    room_id: &RoomId,
    alias: Option<OwnedRoomAliasId>,
) -> Result<(), HubError> {
    let stored = stored_addresses(session, room_id).await?;
    let alt_aliases = match &alias {
        Some(alias) => without(stored.alt_aliases, alias),
        None => stored.alt_aliases,
    };
    let addresses = RoomAddresses {
        canonical_alias: alias,
        alt_aliases,
    };
    write_addresses(session, room_id, addresses).await
}

async fn write_addresses(
    session: &Session,
    room_id: &RoomId,
    addresses: RoomAddresses,
) -> Result<(), HubError> {
    let mut content = RoomCanonicalAliasEventContent::new();
    content.alias = addresses.canonical_alias;
    content.alt_aliases = addresses.alt_aliases;
    let event_type = StateEventType::RoomCanonicalAlias;
    let failure = "Failed to change the main address";
    change_state(session, room_id, event_type, &content, failure).await
}

/// A notice the server missed is not sent again: it could land after the one
/// withdrawing it, and Dart sends the next one once this one has settled.
pub async fn send_typing_notice(
    account: &Account,
    room_id: &str,
    typing: bool,
) -> Result<(), HubError> {
    let session = session_of(account)?;
    let room_id = joined_room(&session, room_id).await?;
    let typing = match typing {
        true => Typing::Yes(TypingInfo::new(TYPING_TIMEOUT)),
        false => Typing::No,
    };
    let request = create_typing_event::v3::Request::new(own_user(&session)?, room_id, typing);
    while_running(account, session.net.send(request))
        .await?
        .map(|_| ())
        .map_err(|error| error.to_hub("Failed to send typing notice"))
}

/// Joins the room that replaced `room_id`, unless the user is in it already,
/// and returns its id.
pub async fn join_successor_room(account: &Account, room_id: &str) -> Result<String, HubError> {
    let session = session_of(account)?;
    let room_id = parse_room(room_id)?;
    known_membership(&session, &room_id).await?;
    let successor = session.rooms.successor(&room_id).await;
    let successor = successor
        .map_err(store_failure)?
        .ok_or_else(|| HubError::invalid("The room has not been replaced"))?;
    if successor.is_joined {
        return Ok(successor.room_id.to_string());
    }
    let target = OwnedRoomOrAliasId::from(successor.room_id);
    let mut request = join_room_by_id_or_alias::v3::Request::new(target);
    request.via = successor.via.into_iter().collect();
    let joined = session.send_until_answered(request).await;
    let joined = joined.map_err(|error| error.to_hub("Failed to join the new room"))?;
    finish_join(account, &session, &joined.room_id).await?;
    Ok(joined.room_id.to_string())
}

/// Upgrades the room to the version the details page offers and returns the
/// new room's id.
pub async fn upgrade_room(account: &Account, room_id: &str) -> Result<String, HubError> {
    let session = session_of(account)?;
    let room_id = parse_room(room_id)?;
    known_membership(&session, &room_id).await?;
    while_running(account, async {
        let details = session.rooms.room_details(room_id.clone()).await;
        let details = details.map_err(store_failure)?;
        let offer = match &details {
            Some(details) if details.upgradable_version.is_some() => {
                let versions = fresh_room_versions(&session).await;
                versions.and_then(|versions| upgrade_offer(details, &versions))
            }
            _ => None,
        };
        let offer = offer.ok_or_else(|| HubError::invalid("The room cannot be upgraded"))?;
        let target = RoomVersionId::try_from(offer.target_version)
            .map_err(|error| HubError::invalid(format!("Invalid room version: {error}")))?;
        let request = upgrade_room::v3::Request::new(room_id.clone(), target);
        let response = session.send_waiting_out_limits(request).await;
        let response = response.map_err(|error| error.to_hub("Failed to upgrade the room"))?;
        let replacement = response.replacement_room;
        // The server already made the user a member of the new room. It counts
        // from here on, so the app can open it right away. The upgrade cannot
        // be undone, so failing here must not report it as failed.
        if let Err(error) = finish_join(account, &session, &replacement).await {
            eprintln!("meteor: taking in the room that replaced an upgraded room failed: {error}");
        }
        Ok(replacement.to_string())
    })
    .await?
}

#[cfg(test)]
#[path = "rooms_settings_tests.rs"]
mod tests;
