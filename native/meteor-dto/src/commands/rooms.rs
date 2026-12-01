//! The arguments of the rooms commands.

use crate::{
    Dart, FavouriteOrderData, HistoryVisibilityData, JoinRuleData, NewRoomAccessData,
    PowerLevelActionData, RoomPriorityData, SpaceJoinActionData,
};
use serde::Deserialize;

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DeclineKnockRequestArgs {
    pub room_id: String,
    pub user_id: String,
    pub reason: Option<String>,
    #[dart(default = "false")]
    pub ban: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MarkKnockRequestsSeenArgs {
    pub room_id: String,
    pub user_ids: Vec<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DiscoverRoomsArgs {
    pub homeserver: String,
    pub query: String,
    #[serde(default)]
    #[dart(default = "false")]
    pub spaces_only: bool,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LookupRoomAddressArgs {
    pub query: String,
    #[serde(default)]
    #[dart(default = "const []")]
    pub via: Vec<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PreviewRoomArgs {
    pub room_id_or_alias: String,
    #[serde(default)]
    #[dart(default = "const []")]
    pub via: Vec<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct KnockRoomArgs {
    pub room_id_or_alias: String,
    #[serde(default)]
    #[dart(default = "const []")]
    pub via: Vec<String>,
    pub reason: Option<String>,
    #[dart(default = "SpaceJoinAction.knock")]
    pub join_action: SpaceJoinActionData,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct JoinRoomArgs {
    pub room_id_or_alias: String,
    #[serde(default)]
    #[dart(default = "const []")]
    pub via: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct QueryArgs {
    pub query: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SpaceArgs {
    pub space_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct JoinSpaceRoomArgs {
    pub room_id: String,
    #[serde(default)]
    pub via: Vec<String>,
    pub join_action: SpaceJoinActionData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CreateSpaceArgs {
    pub name: String,
    pub topic: Option<String>,
    pub alias_localpart: Option<String>,
    pub is_public: bool,
    pub avatar_content_type: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AddRoomsToSpaceArgs {
    pub space_id: String,
    pub room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LeaveSpaceArgs {
    pub space_id: String,
    pub room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CreateRoomArgs {
    pub name: String,
    pub topic: Option<String>,
    pub room_alias_name: Option<String>,
    pub invite_user_ids: Vec<String>,
    #[serde(flatten)]
    pub access: NewRoomAccessData,
    pub is_encrypted: bool,
    pub parent_space_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ReportRoomArgs {
    pub room_id: String,
    pub reason: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomDirectArgs {
    pub room_id: String,
    pub is_direct: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomMemberProfilesArgs {
    pub room_id: String,
    pub user_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ModerationArgs {
    pub room_id: String,
    pub user_id: String,
    pub reason: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MemberPowerLevelArgs {
    pub room_id: String,
    pub user_id: String,
    pub power_level: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PowerLevelThresholdArgs {
    pub room_id: String,
    pub action: PowerLevelActionData,
    pub power_level: i64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomMarkedUnreadArgs {
    pub room_id: String,
    pub unread: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomPriorityArgs {
    pub room_id: String,
    pub priority: RoomPriorityData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomFavouriteOrdersArgs {
    pub orders: Vec<FavouriteOrderData>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomFoldersArgs {
    pub room_id: String,
    pub added: Vec<String>,
    pub removed: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SaveRoomFolderArgs {
    pub previous_name: Option<String>,
    pub name: String,
    pub added_room_ids: Vec<String>,
    pub removed_room_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct InterruptedRoomFolderSaveArgs {
    pub previous_name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DeleteRoomFolderArgs {
    pub name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetMyRoomNicknameArgs {
    pub room_id: String,
    pub nickname: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomNameArgs {
    pub room_id: String,
    pub name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomTopicArgs {
    pub room_id: String,
    pub topic: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomAvatarArgs {
    pub room_id: String,
    pub avatar_url: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomAvatarArgs {
    pub room_id: String,
    pub content_type: Option<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomJoinRuleArgs {
    pub room_id: String,
    pub join_rule: JoinRuleData,
    #[serde(default)]
    #[dart(default = "const []")]
    pub allowed_space_ids: Vec<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomHistoryVisibilityArgs {
    pub room_id: String,
    #[dart(name = "visibility")]
    pub history_visibility: HistoryVisibilityData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomDirectoryVisibilityArgs {
    pub room_id: String,
    pub published: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AddRoomAliasArgs {
    pub room_id: String,
    pub localpart: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RoomAliasArgs {
    pub room_id: String,
    pub alias: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomCanonicalAliasArgs {
    pub room_id: String,
    pub alias: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendTypingNoticeArgs {
    pub room_id: String,
    pub typing: bool,
}
