use crate::Dart;
use serde::Serialize;

/// What is known about a user's `m.presence`. `Unknown` covers servers with
/// presence disabled and users we have never received presence for.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(equality)]
pub struct UserPresenceData {
    pub user_id: String,
    #[dart(name = "state")]
    pub presence: PresenceStateData,
    /// Unix time of the user's last activity, derived from `last_active_ago`
    /// when the presence was received; absent when no fresh value is known.
    #[dart(name = "lastActive", reads_as = "DateTime")]
    pub last_active_millis: Option<i64>,
    #[dart(default = "false")]
    pub currently_active: bool,
    #[dart(name = "statusMessage")]
    pub status_msg: Option<String>,
}

/// A user's Matrix presence. [unknown] means the server does not share
/// presence (or has not told us yet), so the UI shows nothing at all.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum PresenceStateData {
    Online,
    Unavailable,
    Offline,
    Unknown,
}
