use super::*;

#[derive(Deserialize, DartSignal)]
pub struct RequestAccountInfo;

#[derive(Serialize, RustSignal)]
pub struct AccountInfoResponse {
    pub matrix_id: String,
    pub display_name: String,
}
