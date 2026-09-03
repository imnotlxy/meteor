use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountInfoData {
    pub matrix_id: String,
    pub display_name: String,
    pub avatar_url: Option<String>,
}
