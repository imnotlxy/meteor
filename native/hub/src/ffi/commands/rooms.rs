//! The commands of the rooms domain.

use super::{
    Call, Routed,
    support::{BytesResultExt, parse, unit},
};
use crate::ffi::runtime::CommandOutput;
use meteor_dto::{
    FavouriteOrderData, HistoryVisibilityData, JoinRuleData, NewRoomAccessData,
    PowerLevelActionData, RoomPriorityData, SpaceJoinActionData,
};
use meteor_matrix::ops::{self, FolderSave, NewRoom};
use serde::Deserialize;

pub(super) fn dispatch(call: Call<'_>) -> Routed<'_> {
    match call.name {
        "create_room" => Ok(Box::pin(async move {
            let args: CreateRoomArgs = parse(call.args)?;
            let created = ops::create_room(call.account()?, args.into()).await?;
            CommandOutput::json(&created)
        })),
        "create_direct_chat" => Ok(Box::pin(async move {
            let args: UserArgs = parse(call.args)?;
            let room_id = ops::create_direct_chat(call.account()?, &args.user_id).await?;
            CommandOutput::json(&room_id)
        })),
        "invite_user_to_room" => Ok(Box::pin(async move {
            let args: RoomUserArgs = parse(call.args)?;
            ops::invite_user_to_room(call.account()?, &args.room_id, &args.user_id).await?;
            unit()
        })),
        "accept_room_invite" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::accept_room_invite(call.account()?, &args.room_id).await?;
            unit()
        })),
        "reject_room_invite" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::reject_room_invite(call.account()?, &args.room_id).await?;
            unit()
        })),
        "leave_room" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::leave_room(call.account()?, &args.room_id).await?;
            unit()
        })),
        "report_room" => Ok(Box::pin(async move {
            let args: ReportRoomArgs = parse(call.args)?;
            ops::report_room(call.account()?, &args.room_id, &args.reason).await?;
            unit()
        })),
        "set_room_direct" => Ok(Box::pin(async move {
            let args: SetRoomDirectArgs = parse(call.args)?;
            ops::set_room_direct(call.account()?, &args.room_id, args.is_direct).await?;
            unit()
        })),
        "room_members" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::room_members(call.account()?, &args.room_id).await?)
        })),
        "room_member_profiles" => Ok(Box::pin(async move {
            let args: RoomMemberProfilesArgs = parse(call.args)?;
            let account = call.account()?;
            let profiles =
                ops::room_member_profiles(account, &args.room_id, &args.user_ids).await?;
            CommandOutput::json(&profiles)
        })),
        "message_senders" => Ok(Box::pin(async move {
            let args: QueryArgs = parse(call.args)?;
            CommandOutput::json(&ops::message_senders(call.account()?, &args.query).await?)
        })),
        "kick_room_member" => Ok(Box::pin(async move {
            let args: ModerationArgs = parse(call.args)?;
            let account = call.account()?;
            ops::kick_room_member(account, &args.room_id, &args.user_id, args.reason).await?;
            unit()
        })),
        "ban_room_member" => Ok(Box::pin(async move {
            let args: ModerationArgs = parse(call.args)?;
            let account = call.account()?;
            ops::ban_room_member(account, &args.room_id, &args.user_id, args.reason).await?;
            unit()
        })),
        "unban_room_member" => Ok(Box::pin(async move {
            let args: RoomUserArgs = parse(call.args)?;
            ops::unban_room_member(call.account()?, &args.room_id, &args.user_id).await?;
            unit()
        })),
        "set_room_member_power_level" => Ok(Box::pin(async move {
            let args: MemberPowerLevelArgs = parse(call.args)?;
            let account = call.account()?;
            ops::set_room_member_power_level(
                account,
                &args.room_id,
                &args.user_id,
                args.power_level,
            )
            .await?;
            unit()
        })),
        "room_power_level_settings" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            let account = call.account()?;
            CommandOutput::json(&ops::room_power_level_settings(account, &args.room_id).await?)
        })),
        "set_room_power_level_threshold" => Ok(Box::pin(async move {
            let args: PowerLevelThresholdArgs = parse(call.args)?;
            let account = call.account()?;
            ops::set_room_power_level_threshold(
                account,
                &args.room_id,
                args.action,
                args.power_level,
            )
            .await?;
            unit()
        })),
        "knock_requests" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::room_knock_requests(call.account()?, &args.room_id).await?)
        })),
        "accept_knock_request" => Ok(Box::pin(async move {
            let args: RoomUserArgs = parse(call.args)?;
            ops::accept_knock_request(call.account()?, &args.room_id, &args.user_id).await?;
            unit()
        })),
        "decline_knock_request" => Ok(Box::pin(async move {
            let args: DeclineKnockRequestArgs = parse(call.args)?;
            let account = call.account()?;
            ops::decline_knock_request(
                account,
                &args.room_id,
                &args.user_id,
                args.reason,
                args.ban,
            )
            .await?;
            unit()
        })),
        "mark_knock_requests_seen" => Ok(Box::pin(async move {
            let args: MarkKnockRequestsSeenArgs = parse(call.args)?;
            let account = call.account()?;
            ops::mark_knock_requests_seen(account, &args.room_id, &args.user_ids).await?;
            unit()
        })),
        "discover_rooms" => Ok(Box::pin(async move {
            let args: DiscoverRoomsArgs = parse(call.args)?;
            let account = call.account()?;
            let rooms = ops::discover_rooms(
                account,
                &args.homeserver,
                &args.query,
                args.spaces_only,
                &call.retries,
            )
            .await?;
            CommandOutput::json(&rooms)
        })),
        "lookup_room_address" => Ok(Box::pin(async move {
            let args: LookupRoomAddressArgs = parse(call.args)?;
            let account = call.account()?;
            CommandOutput::json(&ops::lookup_room_address(account, &args.query, &args.via).await?)
        })),
        "preview_room" => Ok(Box::pin(async move {
            let args: PreviewRoomArgs = parse(call.args)?;
            let account = call.account()?;
            let preview = ops::preview_room(account, &args.room_id_or_alias, &args.via).await?;
            CommandOutput::json(&preview)
        })),
        "knock_discovered_room" => Ok(Box::pin(async move {
            let args: KnockRoomArgs = parse(call.args)?;
            let outcome = ops::knock_discovered_room(
                call.account()?,
                &args.room_id_or_alias,
                &args.via,
                args.reason,
                args.join_action,
            )
            .await?;
            CommandOutput::json(&outcome)
        })),
        "own_membership" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::own_membership(call.account()?, &args.room_id).await?)
        })),
        "retract_knock" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::retract_knock(call.account()?, &args.room_id).await?;
            unit()
        })),
        "join_discovered_room" => Ok(Box::pin(async move {
            let args: JoinRoomArgs = parse(call.args)?;
            let account = call.account()?;
            let room_id =
                ops::join_discovered_room(account, &args.room_id_or_alias, &args.via).await?;
            CommandOutput::json(&room_id)
        })),
        "room_permalink" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::room_permalink(call.account()?, &args.room_id).await?)
        })),
        "search_direct_chat_users" => Ok(Box::pin(async move {
            let args: QueryArgs = parse(call.args)?;
            let users =
                ops::search_direct_chat_users(call.account()?, &args.query, &call.retries).await?;
            CommandOutput::json(&users)
        })),
        "lookup_direct_chat_user" => Ok(Box::pin(async move {
            let args: QueryArgs = parse(call.args)?;
            CommandOutput::json(&ops::lookup_direct_chat_user(call.account()?, &args.query).await?)
        })),
        "space_list" => Ok(Box::pin(async move {
            CommandOutput::json(&ops::space_list(call.account()?).await?)
        })),
        "open_space_room_list" => Ok(Box::pin(async move {
            let args: SpaceArgs = parse(call.args)?;
            CommandOutput::json(&ops::open_space_room_list(call.account()?, &args.space_id).await?)
        })),
        "paginate_space_room_list" => Ok(Box::pin(async move {
            let args: SpaceArgs = parse(call.args)?;
            ops::paginate_space_room_list(call.account()?, &args.space_id).await?;
            unit()
        })),
        "reload_space_room_list" => Ok(Box::pin(async move {
            let args: SpaceArgs = parse(call.args)?;
            ops::reload_space_room_list(call.account()?, &args.space_id).await?;
            unit()
        })),
        "close_space_room_list" => Ok(Box::pin(async move {
            let args: SpaceArgs = parse(call.args)?;
            ops::close_space_room_list(call.account()?, &args.space_id).await?;
            unit()
        })),
        "join_space_room" => Ok(Box::pin(async move {
            let args: JoinSpaceRoomArgs = parse(call.args)?;
            let account = call.account()?;
            let outcome =
                ops::join_space_room(account, &args.room_id, &args.via, args.join_action).await?;
            CommandOutput::json(&outcome)
        })),
        "create_space" => Ok(Box::pin(async move {
            let args: CreateSpaceArgs = parse(call.args)?;
            let account = call.issued.account()?;
            let new = ops::NewSpace {
                name: args.name,
                topic: args.topic,
                alias: args.alias_localpart,
                is_public: args.is_public,
                avatar_content_type: args.avatar_content_type,
                avatar: call.payload,
            };
            CommandOutput::json(&ops::create_space(account, new).await?)
        })),
        "add_rooms_to_space" => Ok(Box::pin(async move {
            let args: AddRoomsToSpaceArgs = parse(call.args)?;
            let account = call.account()?;
            let added = ops::add_rooms_to_space(account, &args.space_id, args.room_ids).await?;
            CommandOutput::json(&added)
        })),
        "leave_space_preview" => Ok(Box::pin(async move {
            let args: SpaceArgs = parse(call.args)?;
            CommandOutput::json(&ops::leave_space_preview(call.account()?, &args.space_id).await?)
        })),
        "leave_space" => Ok(Box::pin(async move {
            let args: LeaveSpaceArgs = parse(call.args)?;
            ops::leave_space(call.account()?, &args.space_id, args.room_ids).await?;
            unit()
        })),
        "mark_room_as_read" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::mark_room_as_read(call.account()?, &args.room_id).await?;
            unit()
        })),
        "set_room_marked_unread" => Ok(Box::pin(async move {
            let args: SetRoomMarkedUnreadArgs = parse(call.args)?;
            ops::set_room_marked_unread(call.account()?, &args.room_id, args.unread).await?;
            unit()
        })),
        "set_room_priority" => Ok(Box::pin(async move {
            let args: SetRoomPriorityArgs = parse(call.args)?;
            ops::set_room_priority(call.account()?, &args.room_id, args.priority).await?;
            unit()
        })),
        "set_room_favourite_orders" => Ok(Box::pin(async move {
            let args: SetRoomFavouriteOrdersArgs = parse(call.args)?;
            ops::set_room_favourite_orders(call.account()?, &args.orders).await?;
            unit()
        })),
        "set_room_folders" => Ok(Box::pin(async move {
            let args: SetRoomFoldersArgs = parse(call.args)?;
            ops::set_room_folders(call.account()?, &args.room_id, &args.added, &args.removed)
                .await?;
            unit()
        })),
        "save_room_folder" => Ok(Box::pin(async move {
            let args: SaveRoomFolderArgs = parse(call.args)?;
            let save = FolderSave {
                previous_name: args.previous_name.as_deref(),
                name: &args.name,
                added_room_ids: &args.added_room_ids,
                removed_room_ids: &args.removed_room_ids,
            };
            ops::save_room_folder(call.account()?, save).await?;
            unit()
        })),
        "interrupted_room_folder_save" => Ok(Box::pin(async move {
            let args: InterruptedRoomFolderSaveArgs = parse(call.args)?;
            CommandOutput::json(
                &ops::interrupted_room_folder_save(call.account()?, &args.previous_name).await?,
            )
        })),
        "delete_room_folder" => Ok(Box::pin(async move {
            let args: DeleteRoomFolderArgs = parse(call.args)?;
            ops::delete_room_folder(call.account()?, &args.name).await?;
            unit()
        })),
        "room_encryption" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::room_encryption(call.account()?, &args.room_id).await?)
        })),
        "room_details" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::room_details(call.account()?, &args.room_id).await?)
        })),
        "set_my_room_nickname" => Ok(Box::pin(async move {
            let args: SetMyRoomNicknameArgs = parse(call.args)?;
            ops::set_my_room_nickname(call.account()?, &args.room_id, args.nickname).await?;
            unit()
        })),
        "set_room_name" => Ok(Box::pin(async move {
            let args: SetRoomNameArgs = parse(call.args)?;
            ops::set_room_name(call.account()?, &args.room_id, &args.name).await?;
            unit()
        })),
        "set_room_topic" => Ok(Box::pin(async move {
            let args: SetRoomTopicArgs = parse(call.args)?;
            ops::set_room_topic(call.account()?, &args.room_id, args.topic.as_deref()).await?;
            unit()
        })),
        "room_avatar" => Ok(Box::pin(async move {
            let a: RoomAvatarArgs = parse(call.args)?;
            ops::room_avatar(
                call.account()?,
                &a.room_id,
                &a.avatar_url,
                a.width,
                a.height,
            )
            .await
            .optional_bytes()
        })),
        "set_room_avatar" => Ok(Box::pin(async move {
            let args: SetRoomAvatarArgs = parse(call.args)?;
            let account = call.issued.account()?;
            let content_type = args.content_type.as_deref();
            ops::set_room_avatar(account, &args.room_id, content_type, call.payload).await?;
            unit()
        })),
        "remove_room_avatar" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::remove_room_avatar(call.account()?, &args.room_id).await?;
            unit()
        })),
        "room_security_settings" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::room_security_settings(call.account()?, &args.room_id).await?)
        })),
        "set_room_join_rule" => Ok(Box::pin(async move {
            let args: SetRoomJoinRuleArgs = parse(call.args)?;
            ops::set_room_join_rule(
                call.account()?,
                &args.room_id,
                args.join_rule,
                &args.allowed_space_ids,
            )
            .await?;
            unit()
        })),
        "set_room_history_visibility" => Ok(Box::pin(async move {
            let args: SetRoomHistoryVisibilityArgs = parse(call.args)?;
            ops::set_room_history_visibility(
                call.account()?,
                &args.room_id,
                args.history_visibility,
            )
            .await?;
            unit()
        })),
        "enable_room_encryption" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            ops::enable_room_encryption(call.account()?, &args.room_id).await?;
            unit()
        })),
        "set_room_directory_visibility" => Ok(Box::pin(async move {
            let args: SetRoomDirectoryVisibilityArgs = parse(call.args)?;
            ops::set_room_directory_visibility(call.account()?, &args.room_id, args.published)
                .await?;
            unit()
        })),
        "add_room_alias" => Ok(Box::pin(async move {
            let args: AddRoomAliasArgs = parse(call.args)?;
            CommandOutput::json(
                &ops::add_room_alias(call.account()?, &args.room_id, &args.localpart).await?,
            )
        })),
        "remove_room_alias" => Ok(Box::pin(async move {
            let args: RoomAliasArgs = parse(call.args)?;
            ops::remove_room_alias(call.account()?, &args.room_id, &args.alias).await?;
            unit()
        })),
        "set_room_canonical_alias" => Ok(Box::pin(async move {
            let args: SetRoomCanonicalAliasArgs = parse(call.args)?;
            ops::set_room_canonical_alias(call.account()?, &args.room_id, args.alias.as_deref())
                .await?;
            unit()
        })),
        "send_typing_notice" => Ok(Box::pin(async move {
            let args: SendTypingNoticeArgs = parse(call.args)?;
            ops::send_typing_notice(call.account()?, &args.room_id, args.typing).await?;
            unit()
        })),
        "upgrade_room" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::upgrade_room(call.account()?, &args.room_id).await?)
        })),
        "join_successor_room" => Ok(Box::pin(async move {
            let args: RoomArgs = parse(call.args)?;
            CommandOutput::json(&ops::join_successor_room(call.account()?, &args.room_id).await?)
        })),
        _ => Err(call),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeclineKnockRequestArgs {
    room_id: String,
    user_id: String,
    reason: Option<String>,
    ban: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MarkKnockRequestsSeenArgs {
    room_id: String,
    user_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DiscoverRoomsArgs {
    homeserver: String,
    query: String,
    #[serde(default)]
    spaces_only: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LookupRoomAddressArgs {
    query: String,
    #[serde(default)]
    via: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreviewRoomArgs {
    room_id_or_alias: String,
    #[serde(default)]
    via: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct KnockRoomArgs {
    room_id_or_alias: String,
    #[serde(default)]
    via: Vec<String>,
    reason: Option<String>,
    join_action: SpaceJoinActionData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct JoinRoomArgs {
    room_id_or_alias: String,
    #[serde(default)]
    via: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct QueryArgs {
    query: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SpaceArgs {
    space_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct JoinSpaceRoomArgs {
    room_id: String,
    #[serde(default)]
    via: Vec<String>,
    join_action: SpaceJoinActionData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CreateSpaceArgs {
    name: String,
    topic: Option<String>,
    alias_localpart: Option<String>,
    is_public: bool,
    avatar_content_type: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddRoomsToSpaceArgs {
    space_id: String,
    room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LeaveSpaceArgs {
    space_id: String,
    room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CreateRoomArgs {
    name: String,
    topic: Option<String>,
    room_alias_name: Option<String>,
    invite_user_ids: Vec<String>,
    #[serde(flatten)]
    access: NewRoomAccessData,
    is_encrypted: bool,
    parent_space_id: Option<String>,
}

impl From<CreateRoomArgs> for NewRoom {
    fn from(args: CreateRoomArgs) -> Self {
        Self {
            name: args.name,
            topic: args.topic,
            alias: args.room_alias_name,
            invitees: args.invite_user_ids,
            access: args.access,
            is_encrypted: args.is_encrypted,
            parent_space: args.parent_space_id,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserArgs {
    user_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomArgs {
    room_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomUserArgs {
    room_id: String,
    user_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReportRoomArgs {
    room_id: String,
    reason: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomDirectArgs {
    room_id: String,
    is_direct: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomMemberProfilesArgs {
    room_id: String,
    user_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ModerationArgs {
    room_id: String,
    user_id: String,
    reason: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MemberPowerLevelArgs {
    room_id: String,
    user_id: String,
    power_level: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PowerLevelThresholdArgs {
    room_id: String,
    action: PowerLevelActionData,
    power_level: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomMarkedUnreadArgs {
    room_id: String,
    unread: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomPriorityArgs {
    room_id: String,
    priority: RoomPriorityData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomFavouriteOrdersArgs {
    orders: Vec<FavouriteOrderData>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomFoldersArgs {
    room_id: String,
    added: Vec<String>,
    removed: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SaveRoomFolderArgs {
    previous_name: Option<String>,
    name: String,
    added_room_ids: Vec<String>,
    removed_room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct InterruptedRoomFolderSaveArgs {
    previous_name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeleteRoomFolderArgs {
    name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetMyRoomNicknameArgs {
    room_id: String,
    nickname: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomNameArgs {
    room_id: String,
    name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomTopicArgs {
    room_id: String,
    topic: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomAvatarArgs {
    room_id: String,
    avatar_url: String,
    width: u32,
    height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomAvatarArgs {
    room_id: String,
    content_type: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomJoinRuleArgs {
    room_id: String,
    join_rule: JoinRuleData,
    #[serde(default)]
    allowed_space_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomHistoryVisibilityArgs {
    room_id: String,
    history_visibility: HistoryVisibilityData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomDirectoryVisibilityArgs {
    room_id: String,
    published: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddRoomAliasArgs {
    room_id: String,
    localpart: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RoomAliasArgs {
    room_id: String,
    alias: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetRoomCanonicalAliasArgs {
    room_id: String,
    alias: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SendTypingNoticeArgs {
    room_id: String,
    typing: bool,
}
