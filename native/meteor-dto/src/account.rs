use crate::Dart;
use serde::{Deserialize, Serialize};

/// UI-facing account profile of the signed-in user.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "AccountProfile")]
pub struct AccountInfoData {
    pub matrix_id: String,
    pub display_name: String,
    pub avatar_url: Option<String>,
}

/// Where the account's password and lifetime are managed. An account signed
/// in through OAuth 2.0 manages them at its authorization server, on the page
/// at `url` if the server names one, so the app has no form for them.
#[derive(Serialize, Debug, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct AccountManagementData {
    pub is_external: bool,
    pub url: Option<String>,
}

/// What waits for the user in an account, as the app icon would count it if
/// the account were in front.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, Default, PartialEq, Eq, Dart)]
#[serde(rename_all = "camelCase")]
pub struct AccountUnreadData {
    #[dart(name = "count", default = "0")]
    pub unread_count: u32,
    #[dart(name = "mentionsCount", default = "0")]
    pub unread_mentions_count: u32,
}

/// One signed-in account, as the account switcher shows it. Everything but
/// the ids is what the account recorded while it last ran.
#[derive(Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct AccountSummaryData {
    /// The opaque id `switch_account` takes.
    pub id: String,
    pub user_id: String,
    pub homeserver_url: String,
    pub display_name: Option<String>,
    pub avatar_url: Option<String>,
    /// A local copy of the avatar, which can be shown while the account
    /// does not run.
    pub avatar_path: Option<String>,
    #[dart(default = "false")]
    pub is_active: bool,
    /// Its session can't start again: a tap signs in anew, not switches.
    #[dart(default = "false")]
    pub needs_sign_in: bool,
    /// As of now for an account that runs, otherwise as of when it stopped.
    #[serde(flatten)]
    #[dart(default = "const AccountUnread()")]
    pub unread: AccountUnreadData,
}

#[derive(Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct AccountsData {
    pub accounts: Vec<AccountSummaryData>,
}

/// MSC4278: where the timeline shows images and videos before the user asks
/// for them. Element writes the same values.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(name = "MediaPreviewMode")]
pub enum MediaPreviewsData {
    #[default]
    On,
    /// Only in rooms whose join rule keeps strangers out.
    Private,
    Off,
}

/// The account's media preview settings as they apply, with the defaults
/// filled in for what the account data leaves out.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(equality)]
pub struct MediaPreviewConfigData {
    #[dart(default = "MediaPreviewMode.on")]
    pub media_previews: MediaPreviewsData,
    #[dart(default = "false")]
    pub hides_invite_avatars: bool,
}
