//! The commands of the rooms domain.

use super::Call;
use super::support::Bytes;
use meteor_dto::HubResult;
use meteor_dto::{
    AddRoomAliasArgs, AddRoomsToSpaceArgs, AddRoomsToSpaceData, AddedRoomAliasData, CreateRoomArgs,
    CreateSpaceArgs, CreatedRoomData, DeclineKnockRequestArgs, DeleteRoomFolderArgs,
    DirectChatUserData, DiscoverRoomData, DiscoverRoomsArgs, InterruptedRoomFolderSaveArgs,
    InterruptedRoomFolderSaveData, JoinRoomArgs, JoinSpaceRoomArgs, JoinSpaceRoomOutcomeData,
    KnockOutcomeData, KnockRequestsData, KnockRoomArgs, LeaveSpaceArgs, LeaveSpaceRoomData,
    LookupRoomAddressArgs, MarkKnockRequestsSeenArgs, MemberPowerLevelArgs, MessageSenderData,
    ModerationArgs, OwnMembershipData, PowerLevelThresholdArgs, PreviewRoomArgs, QueryArgs,
    ReportRoomArgs, RoomAliasArgs, RoomArgs, RoomAvatarArgs, RoomDetailsData,
    RoomMemberProfilesArgs, RoomMemberProfilesData, RoomMembersData, RoomPermalinkData,
    RoomPowerLevelSettingsData, RoomPreviewData, RoomSecuritySettingsData, RoomUserArgs,
    SaveRoomFolderArgs, SendTypingNoticeArgs, SetMyRoomNicknameArgs, SetRoomAvatarArgs,
    SetRoomCanonicalAliasArgs, SetRoomDirectArgs, SetRoomDirectoryVisibilityArgs,
    SetRoomFavouriteOrdersArgs, SetRoomFoldersArgs, SetRoomHistoryVisibilityArgs,
    SetRoomJoinRuleArgs, SetRoomMarkedUnreadArgs, SetRoomNameArgs, SetRoomPriorityArgs,
    SetRoomTopicArgs, SpaceArgs, SpaceRoomData, SpaceRoomListData, UserArgs,
};
use meteor_matrix::ops::{self, FolderSave, NewRoom};

pub(super) async fn create_room(
    call: Call<'_>,
    args: CreateRoomArgs,
) -> HubResult<CreatedRoomData> {
    let created = ops::create_room(call.account()?, new_room(args)).await?;
    Ok(created)
}

pub(super) async fn create_direct_chat(call: Call<'_>, args: UserArgs) -> HubResult<String> {
    let room_id = ops::create_direct_chat(call.account()?, &args.user_id).await?;
    Ok(room_id)
}

pub(super) async fn invite_user_to_room(call: Call<'_>, args: RoomUserArgs) -> HubResult<()> {
    ops::invite_user_to_room(call.account()?, &args.room_id, &args.user_id).await?;
    Ok(())
}

pub(super) async fn accept_room_invite(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::accept_room_invite(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn reject_room_invite(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::reject_room_invite(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn leave_room(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::leave_room(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn report_room(call: Call<'_>, args: ReportRoomArgs) -> HubResult<()> {
    ops::report_room(call.account()?, &args.room_id, &args.reason).await?;
    Ok(())
}

pub(super) async fn set_room_direct(call: Call<'_>, args: SetRoomDirectArgs) -> HubResult<()> {
    ops::set_room_direct(call.account()?, &args.room_id, args.is_direct).await?;
    Ok(())
}

pub(super) async fn room_members(call: Call<'_>, args: RoomArgs) -> HubResult<RoomMembersData> {
    Ok(ops::room_members(call.account()?, &args.room_id).await?)
}

pub(super) async fn room_member_profiles(
    call: Call<'_>,
    args: RoomMemberProfilesArgs,
) -> HubResult<RoomMemberProfilesData> {
    let account = call.account()?;
    let profiles = ops::room_member_profiles(account, &args.room_id, &args.user_ids).await?;
    Ok(profiles)
}

pub(super) async fn message_senders(
    call: Call<'_>,
    args: QueryArgs,
) -> HubResult<Vec<MessageSenderData>> {
    Ok(ops::message_senders(call.account()?, &args.query).await?)
}

pub(super) async fn kick_room_member(call: Call<'_>, args: ModerationArgs) -> HubResult<()> {
    let account = call.account()?;
    ops::kick_room_member(account, &args.room_id, &args.user_id, args.reason).await?;
    Ok(())
}

pub(super) async fn ban_room_member(call: Call<'_>, args: ModerationArgs) -> HubResult<()> {
    let account = call.account()?;
    ops::ban_room_member(account, &args.room_id, &args.user_id, args.reason).await?;
    Ok(())
}

pub(super) async fn unban_room_member(call: Call<'_>, args: RoomUserArgs) -> HubResult<()> {
    ops::unban_room_member(call.account()?, &args.room_id, &args.user_id).await?;
    Ok(())
}

pub(super) async fn set_room_member_power_level(
    call: Call<'_>,
    args: MemberPowerLevelArgs,
) -> HubResult<()> {
    let account = call.account()?;
    ops::set_room_member_power_level(account, &args.room_id, &args.user_id, args.power_level)
        .await?;
    Ok(())
}

pub(super) async fn room_power_level_settings(
    call: Call<'_>,
    args: RoomArgs,
) -> HubResult<RoomPowerLevelSettingsData> {
    let account = call.account()?;
    Ok(ops::room_power_level_settings(account, &args.room_id).await?)
}

pub(super) async fn set_room_power_level_threshold(
    call: Call<'_>,
    args: PowerLevelThresholdArgs,
) -> HubResult<()> {
    let account = call.account()?;
    ops::set_room_power_level_threshold(account, &args.room_id, args.action, args.power_level)
        .await?;
    Ok(())
}

pub(super) async fn knock_requests(call: Call<'_>, args: RoomArgs) -> HubResult<KnockRequestsData> {
    Ok(ops::room_knock_requests(call.account()?, &args.room_id).await?)
}

pub(super) async fn accept_knock_request(call: Call<'_>, args: RoomUserArgs) -> HubResult<()> {
    ops::accept_knock_request(call.account()?, &args.room_id, &args.user_id).await?;
    Ok(())
}

pub(super) async fn decline_knock_request(
    call: Call<'_>,
    args: DeclineKnockRequestArgs,
) -> HubResult<()> {
    let account = call.account()?;
    ops::decline_knock_request(account, &args.room_id, &args.user_id, args.reason, args.ban)
        .await?;
    Ok(())
}

pub(super) async fn mark_knock_requests_seen(
    call: Call<'_>,
    args: MarkKnockRequestsSeenArgs,
) -> HubResult<()> {
    let account = call.account()?;
    ops::mark_knock_requests_seen(account, &args.room_id, &args.user_ids).await?;
    Ok(())
}

pub(super) async fn discover_rooms(
    call: Call<'_>,
    args: DiscoverRoomsArgs,
) -> HubResult<Vec<DiscoverRoomData>> {
    let account = call.account()?;
    let rooms = ops::discover_rooms(
        account,
        &args.homeserver,
        &args.query,
        args.spaces_only,
        &call.retries,
    )
    .await?;
    Ok(rooms)
}

pub(super) async fn lookup_room_address(
    call: Call<'_>,
    args: LookupRoomAddressArgs,
) -> HubResult<Option<DiscoverRoomData>> {
    let account = call.account()?;
    Ok(ops::lookup_room_address(account, &args.query, &args.via).await?)
}

pub(super) async fn preview_room(
    call: Call<'_>,
    args: PreviewRoomArgs,
) -> HubResult<RoomPreviewData> {
    let account = call.account()?;
    let preview = ops::preview_room(account, &args.room_id_or_alias, &args.via).await?;
    Ok(preview)
}

pub(super) async fn knock_discovered_room(
    call: Call<'_>,
    args: KnockRoomArgs,
) -> HubResult<KnockOutcomeData> {
    let outcome = ops::knock_discovered_room(
        call.account()?,
        &args.room_id_or_alias,
        &args.via,
        args.reason,
        args.join_action,
    )
    .await?;
    Ok(outcome)
}

pub(super) async fn own_membership(call: Call<'_>, args: RoomArgs) -> HubResult<OwnMembershipData> {
    Ok(ops::own_membership(call.account()?, &args.room_id).await?)
}

pub(super) async fn retract_knock(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::retract_knock(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn join_discovered_room(call: Call<'_>, args: JoinRoomArgs) -> HubResult<String> {
    let account = call.account()?;
    let room_id = ops::join_discovered_room(account, &args.room_id_or_alias, &args.via).await?;
    Ok(room_id)
}

pub(super) async fn room_permalink(call: Call<'_>, args: RoomArgs) -> HubResult<RoomPermalinkData> {
    Ok(ops::room_permalink(call.account()?, &args.room_id).await?)
}

pub(super) async fn search_direct_chat_users(
    call: Call<'_>,
    args: QueryArgs,
) -> HubResult<Vec<DirectChatUserData>> {
    let users = ops::search_direct_chat_users(call.account()?, &args.query, &call.retries).await?;
    Ok(users)
}

pub(super) async fn lookup_direct_chat_user(
    call: Call<'_>,
    args: QueryArgs,
) -> HubResult<Option<DirectChatUserData>> {
    Ok(ops::lookup_direct_chat_user(call.account()?, &args.query).await?)
}

pub(super) async fn space_list(call: Call<'_>) -> HubResult<Vec<SpaceRoomData>> {
    Ok(ops::space_list(call.account()?).await?)
}

pub(super) async fn open_space_room_list(
    call: Call<'_>,
    args: SpaceArgs,
) -> HubResult<SpaceRoomListData> {
    Ok(ops::open_space_room_list(call.account()?, &args.space_id).await?)
}

pub(super) async fn paginate_space_room_list(call: Call<'_>, args: SpaceArgs) -> HubResult<()> {
    ops::paginate_space_room_list(call.account()?, &args.space_id).await?;
    Ok(())
}

pub(super) async fn reload_space_room_list(call: Call<'_>, args: SpaceArgs) -> HubResult<()> {
    ops::reload_space_room_list(call.account()?, &args.space_id).await?;
    Ok(())
}

pub(super) async fn close_space_room_list(call: Call<'_>, args: SpaceArgs) -> HubResult<()> {
    ops::close_space_room_list(call.account()?, &args.space_id).await?;
    Ok(())
}

pub(super) async fn join_space_room(
    call: Call<'_>,
    args: JoinSpaceRoomArgs,
) -> HubResult<JoinSpaceRoomOutcomeData> {
    let account = call.account()?;
    let outcome = ops::join_space_room(account, &args.room_id, &args.via, args.join_action).await?;
    Ok(outcome)
}

pub(super) async fn create_space(call: Call<'_>, args: CreateSpaceArgs) -> HubResult<String> {
    let account = call.issued.account()?;
    let new = ops::NewSpace {
        name: args.name,
        topic: args.topic,
        alias: args.alias_localpart,
        is_public: args.is_public,
        avatar_content_type: args.avatar_content_type,
        avatar: call.payload,
    };
    Ok(ops::create_space(account, new).await?)
}

pub(super) async fn add_rooms_to_space(
    call: Call<'_>,
    args: AddRoomsToSpaceArgs,
) -> HubResult<AddRoomsToSpaceData> {
    let account = call.account()?;
    let added = ops::add_rooms_to_space(account, &args.space_id, args.room_ids).await?;
    Ok(added)
}

pub(super) async fn leave_space_preview(
    call: Call<'_>,
    args: SpaceArgs,
) -> HubResult<Vec<LeaveSpaceRoomData>> {
    Ok(ops::leave_space_preview(call.account()?, &args.space_id).await?)
}

pub(super) async fn leave_space(call: Call<'_>, args: LeaveSpaceArgs) -> HubResult<()> {
    ops::leave_space(call.account()?, &args.space_id, args.room_ids).await?;
    Ok(())
}

pub(super) async fn mark_room_as_read(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::mark_room_as_read(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn set_room_marked_unread(
    call: Call<'_>,
    args: SetRoomMarkedUnreadArgs,
) -> HubResult<()> {
    ops::set_room_marked_unread(call.account()?, &args.room_id, args.unread).await?;
    Ok(())
}

pub(super) async fn set_room_priority(call: Call<'_>, args: SetRoomPriorityArgs) -> HubResult<()> {
    ops::set_room_priority(call.account()?, &args.room_id, args.priority).await?;
    Ok(())
}

pub(super) async fn set_room_favourite_orders(
    call: Call<'_>,
    args: SetRoomFavouriteOrdersArgs,
) -> HubResult<()> {
    ops::set_room_favourite_orders(call.account()?, &args.orders).await?;
    Ok(())
}

pub(super) async fn set_room_folders(call: Call<'_>, args: SetRoomFoldersArgs) -> HubResult<()> {
    ops::set_room_folders(call.account()?, &args.room_id, &args.added, &args.removed).await?;
    Ok(())
}

pub(super) async fn save_room_folder(call: Call<'_>, args: SaveRoomFolderArgs) -> HubResult<()> {
    let save = FolderSave {
        previous_name: args.previous_name.as_deref(),
        name: &args.name,
        added_room_ids: &args.added_room_ids,
        removed_room_ids: &args.removed_room_ids,
    };
    ops::save_room_folder(call.account()?, save).await?;
    Ok(())
}

pub(super) async fn interrupted_room_folder_save(
    call: Call<'_>,
    args: InterruptedRoomFolderSaveArgs,
) -> HubResult<Option<InterruptedRoomFolderSaveData>> {
    Ok(ops::interrupted_room_folder_save(call.account()?, &args.previous_name).await?)
}

pub(super) async fn delete_room_folder(
    call: Call<'_>,
    args: DeleteRoomFolderArgs,
) -> HubResult<()> {
    ops::delete_room_folder(call.account()?, &args.name).await?;
    Ok(())
}

pub(super) async fn room_encryption(call: Call<'_>, args: RoomArgs) -> HubResult<bool> {
    Ok(ops::room_encryption(call.account()?, &args.room_id).await?)
}

pub(super) async fn room_details(call: Call<'_>, args: RoomArgs) -> HubResult<RoomDetailsData> {
    Ok(ops::room_details(call.account()?, &args.room_id).await?)
}

pub(super) async fn set_my_room_nickname(
    call: Call<'_>,
    args: SetMyRoomNicknameArgs,
) -> HubResult<()> {
    ops::set_my_room_nickname(call.account()?, &args.room_id, args.nickname).await?;
    Ok(())
}

pub(super) async fn set_room_name(call: Call<'_>, args: SetRoomNameArgs) -> HubResult<()> {
    ops::set_room_name(call.account()?, &args.room_id, &args.name).await?;
    Ok(())
}

pub(super) async fn set_room_topic(call: Call<'_>, args: SetRoomTopicArgs) -> HubResult<()> {
    ops::set_room_topic(call.account()?, &args.room_id, args.topic.as_deref()).await?;
    Ok(())
}

pub(super) async fn room_avatar(call: Call<'_>, a: RoomAvatarArgs) -> HubResult<Bytes> {
    Ok(ops::room_avatar(
        call.account()?,
        &a.room_id,
        &a.avatar_url,
        a.width,
        a.height,
    )
    .await
    .map(Bytes)?)
}

pub(super) async fn set_room_avatar(call: Call<'_>, args: SetRoomAvatarArgs) -> HubResult<()> {
    let account = call.issued.account()?;
    let content_type = args.content_type.as_deref();
    ops::set_room_avatar(account, &args.room_id, content_type, call.payload).await?;
    Ok(())
}

pub(super) async fn remove_room_avatar(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::remove_room_avatar(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn room_security_settings(
    call: Call<'_>,
    args: RoomArgs,
) -> HubResult<RoomSecuritySettingsData> {
    Ok(ops::room_security_settings(call.account()?, &args.room_id).await?)
}

pub(super) async fn set_room_join_rule(call: Call<'_>, args: SetRoomJoinRuleArgs) -> HubResult<()> {
    ops::set_room_join_rule(
        call.account()?,
        &args.room_id,
        args.join_rule,
        &args.allowed_space_ids,
    )
    .await?;
    Ok(())
}

pub(super) async fn set_room_history_visibility(
    call: Call<'_>,
    args: SetRoomHistoryVisibilityArgs,
) -> HubResult<()> {
    ops::set_room_history_visibility(call.account()?, &args.room_id, args.history_visibility)
        .await?;
    Ok(())
}

pub(super) async fn enable_room_encryption(call: Call<'_>, args: RoomArgs) -> HubResult<()> {
    ops::enable_room_encryption(call.account()?, &args.room_id).await?;
    Ok(())
}

pub(super) async fn set_room_directory_visibility(
    call: Call<'_>,
    args: SetRoomDirectoryVisibilityArgs,
) -> HubResult<()> {
    ops::set_room_directory_visibility(call.account()?, &args.room_id, args.published).await?;
    Ok(())
}

pub(super) async fn add_room_alias(
    call: Call<'_>,
    args: AddRoomAliasArgs,
) -> HubResult<AddedRoomAliasData> {
    Ok(ops::add_room_alias(call.account()?, &args.room_id, &args.localpart).await?)
}

pub(super) async fn remove_room_alias(call: Call<'_>, args: RoomAliasArgs) -> HubResult<()> {
    ops::remove_room_alias(call.account()?, &args.room_id, &args.alias).await?;
    Ok(())
}

pub(super) async fn set_room_canonical_alias(
    call: Call<'_>,
    args: SetRoomCanonicalAliasArgs,
) -> HubResult<()> {
    ops::set_room_canonical_alias(call.account()?, &args.room_id, args.alias.as_deref()).await?;
    Ok(())
}

pub(super) async fn send_typing_notice(
    call: Call<'_>,
    args: SendTypingNoticeArgs,
) -> HubResult<()> {
    ops::send_typing_notice(call.account()?, &args.room_id, args.typing).await?;
    Ok(())
}

pub(super) async fn upgrade_room(call: Call<'_>, args: RoomArgs) -> HubResult<String> {
    Ok(ops::upgrade_room(call.account()?, &args.room_id).await?)
}

pub(super) async fn join_successor_room(call: Call<'_>, args: RoomArgs) -> HubResult<String> {
    Ok(ops::join_successor_room(call.account()?, &args.room_id).await?)
}

fn new_room(args: CreateRoomArgs) -> NewRoom {
    NewRoom {
        name: args.name,
        topic: args.topic,
        alias: args.room_alias_name,
        invitees: args.invite_user_ids,
        access: args.access,
        is_encrypted: args.is_encrypted,
        parent_space: args.parent_space_id,
    }
}
