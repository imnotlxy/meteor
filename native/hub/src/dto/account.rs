use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountInfoData {
    pub matrix_id: String,
    pub display_name: String,
    pub avatar_url: Option<String>,
}

/// One signed-in account, as the account switcher shows it. Everything but
/// the ids is what the account recorded while it last ran.
#[derive(Serialize)]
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
    pub is_active: bool,
}

#[derive(Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct AccountsData {
    pub accounts: Vec<AccountSummaryData>,
}
