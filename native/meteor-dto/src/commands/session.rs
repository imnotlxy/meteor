//! The arguments of the session commands.

use crate::{BrowserLoginPage, ComposerDraftData, ComposerDraftSlotData, Dart};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StorageArgs {
    pub data_dir: String,
    #[serde(default)]
    pub hide_unknown_events: bool,
    #[serde(default = "default_true")]
    pub send_read_receipts: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HideUnknownEventsArgs {
    pub hide: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendReadReceiptsArgs {
    pub send: bool,
}

/// The device's switches for notifications as the app has them, which the
/// running accounts go by from here on, whatever the settings file says.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NotificationSwitchesArgs {
    pub enabled: bool,
    pub mentions_only: bool,
}

/// The languages to word notifications in where the settings name none, best
/// first and separated by commas: the one the app's interface shows.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NotificationLocalesArgs {
    pub locales: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ServerArgs {
    pub server_name_or_url: String,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LoginArgs {
    pub homeserver_url: String,
    pub username: String,
    pub password: String,
    #[dart(skip_if_null)]
    pub expected_user_id: Option<String>,
    /// Only `meteor-headless` names a device.
    #[serde(default)]
    pub device_id: Option<String>,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct OAuthLoginArgs {
    pub server_name_or_url: String,
    /// Starts at the server's registration instead of its login.
    #[serde(default)]
    #[dart(default = "false")]
    pub create_account: bool,
    #[dart(skip_if_null)]
    pub expected_user_id: Option<String>,
    pub callback_page: BrowserLoginPage,
}

#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SsoLoginArgs {
    pub server_name_or_url: String,
    #[dart(skip_if_null)]
    pub idp_id: Option<String>,
    #[dart(skip_if_null)]
    pub expected_user_id: Option<String>,
    pub callback_page: BrowserLoginPage,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct BrowserLoginSchemeArgs {
    pub scheme: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SsoProviderIconArgs {
    pub homeserver_url: String,
    pub mxc_uri: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct BrowserLoginAttemptArgs {
    pub attempt: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct OAuthRedirectArgs {
    pub attempt: u64,
    pub redirect_url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct QrLoginStartArgs {
    /// Where the code this device shows leads. Absent when it scanned one,
    /// which comes as the payload.
    pub server_name_or_url: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct QrCheckCodeArgs {
    pub attempt: u64,
    pub code: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct QrVerificationOpenedArgs {
    pub attempt: u64,
    pub opened: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct QrAttemptArgs {
    pub attempt: u64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AccountArgs {
    pub account_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct KeepComposerDraftsArgs {
    pub account_id: String,
    pub drafts: Vec<LeftDraftArgs>,
}

/// A draft its composer had not stored when its account left the front.
#[derive(Deserialize, Dart)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
#[dart(name = "LeftComposerDraft")]
pub struct LeftDraftArgs {
    pub room_id: String,
    #[serde(default)]
    pub thread_root_event_id: Option<String>,
    pub slot: ComposerDraftSlotData,
    pub draft: ComposerDraftData,
}

fn default_true() -> bool {
    true
}
