use crate::signals::AccountInfoResponse;

pub fn account_info() -> AccountInfoResponse {
    AccountInfoResponse {
        matrix_id: "@user:matrix.org".to_owned(),
        display_name: "User Nickname".to_owned(),
    }
}
