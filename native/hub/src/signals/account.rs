use super::*;

#[derive(Deserialize, DartSignal)]
pub struct RequestAccountInfo;

#[derive(Serialize, RustSignal)]
pub struct AccountInfoResponse {
    pub matrix_id: Option<String>,
    pub display_name: Option<String>,
}
