use serde::Serialize;

/// What is known about a user's `m.presence`. `Unknown` covers servers with
/// presence disabled and users we have never received presence for.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UserPresenceData {
    pub user_id: String,
    pub presence: PresenceStateData,
    /// Unix time of the user's last activity, derived from `last_active_ago`
    /// when the presence was received; absent when no fresh value is known.
    pub last_active_millis: Option<i64>,
    pub currently_active: bool,
    pub status_msg: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum PresenceStateData {
    Online,
    Unavailable,
    Offline,
    Unknown,
}
