//! The arguments of the account commands.

use crate::{
    ChatKindData, Dart, DefaultNotificationModeData, ImagePackImageData, MediaPreviewsData,
    NotificationSwitchData, RoomNotificationModeData,
};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AccountAvatarArgs {
    pub avatar_url: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct UpdateAccountProfileArgs {
    pub display_name: Option<String>,
    #[dart(default = "const KeepAvatar()")]
    pub avatar: AvatarChangeArgs,
}

/// The new avatar itself is the command payload.
///
/// Every variant has braces: of one without, serde reads the tag and passes
/// over whatever is beside it, `deny_unknown_fields` or not.
#[derive(Deserialize, Dart)]
#[serde(
    deny_unknown_fields,
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
#[dart(name = "AvatarChange", external = "models/account_profile.dart")]
pub enum AvatarChangeArgs {
    Keep {},
    Replace { content_type: Option<String> },
    Remove {},
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ChangePasswordArgs {
    pub current_password: String,
    pub new_password: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DeactivateAccountArgs {
    pub password: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetUserIgnoredArgs {
    pub user_id: String,
    pub ignored: bool,
}

/// What is left out stays as it is.
#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetMediaPreviewConfigArgs {
    #[dart(skip_if_null)]
    pub media_previews: Option<MediaPreviewsData>,
    #[dart(skip_if_null)]
    pub hides_invite_avatars: Option<bool>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct UserPresencesArgs {
    pub user_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetOwnPresenceArgs {
    pub presence: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetPusherArgs {
    pub pushkey: String,
    pub app_id: String,
    pub gateway_url: String,
    pub data_message: Option<String>,
    pub device_display_name: Option<String>,
    pub lang: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DeletePusherArgs {
    pub pushkey: String,
    pub app_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetRoomNotificationModeArgs {
    pub room_id: String,
    pub mode: RoomNotificationModeData,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetDefaultNotificationModeArgs {
    pub chats: ChatKindData,
    pub mode: DefaultNotificationModeData,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetNotificationSwitchArgs {
    #[dart(name = "notificationSwitch")]
    pub switch: NotificationSwitchData,
    pub enabled: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RenameDeviceArgs {
    pub device_id: String,
    pub display_name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DeleteDeviceArgs {
    pub device_id: String,
    pub password: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct EmojiListArgs {
    pub emoji: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct OptionalRoomArgs {
    pub room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AddImageToUserPackArgs {
    pub image: ImagePackImageData,
    pub room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AddMessageImageToUserPackArgs {
    /// `MediaSource` JSON of the message's image.
    pub source: String,
    pub image: ImagePackImageData,
    pub room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RemoveImageFromUserPackArgs {
    pub shortcode: String,
    pub room_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SetImagePackEnabledGloballyArgs {
    pub pack_room_id: String,
    pub state_key: String,
    pub enabled: bool,
    pub room_id: Option<String>,
}
