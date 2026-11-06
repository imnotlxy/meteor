//! Which challenges a password answers, and what its refusal means.

use super::{PasswordFailure, password_error, supports_password_auth};
use crate::error::NetError;
use http::StatusCode;
use meteor_dto::ErrorCode;
use ruma::api::{
    client::uiaa::{AuthFlow, AuthType, UiaaInfo},
    error::{Error as ApiError, ErrorBody, ErrorKind, LimitExceededErrorData, StandardErrorBody},
};

#[test]
fn accepts_a_password_only_flow() {
    let info = UiaaInfo::new(vec![
        AuthFlow::new(vec![AuthType::EmailIdentity]),
        AuthFlow::new(vec![AuthType::Password]),
    ]);
    assert!(supports_password_auth(&info));
}

#[test]
fn rejects_flows_needing_more_than_a_password() {
    let info = UiaaInfo::new(vec![AuthFlow::new(vec![
        AuthType::Password,
        AuthType::EmailIdentity,
    ])]);
    assert!(!supports_password_auth(&info));
}

fn challenge(auth_error: Option<ErrorKind>, completed: Vec<AuthType>) -> NetError {
    let mut info = UiaaInfo::new(vec![AuthFlow::new(vec![
        AuthType::Password,
        AuthType::EmailIdentity,
    ])]);
    info.session = Some("uiaa-session".to_owned());
    info.completed = completed;
    // Reads like a success, so that a look at the text would show.
    info.auth_error =
        auth_error.map(|kind| Box::new(StandardErrorBody::new(kind, "accepted".to_owned())));
    NetError::Uiaa(Box::new(info))
}

#[test]
fn a_rejected_password_is_incorrect() {
    let error = challenge(Some(ErrorKind::Forbidden), Vec::new());
    assert!(matches!(
        PasswordFailure::of("Failed", &error),
        PasswordFailure::Incorrect(info) if info.session.as_deref() == Some("uiaa-session")
    ));
    assert_eq!(
        password_error("Failed", &error).code,
        ErrorCode::IncorrectPassword
    );
}

/// Used to be reported as a wrong password.
#[test]
fn a_stage_after_the_password_is_not_a_wrong_password() {
    let error = challenge(None, vec![AuthType::Password]);
    assert_eq!(
        password_error("Failed", &error).code,
        ErrorCode::Unsupported
    );
}

#[test]
fn other_stage_errors_keep_their_category() {
    let error = challenge(
        Some(ErrorKind::LimitExceeded(LimitExceededErrorData::new())),
        Vec::new(),
    );
    assert_eq!(
        password_error("Failed", &error).code,
        ErrorCode::RateLimited
    );

    let refused = NetError::Api(ApiError::new(
        StatusCode::FORBIDDEN,
        ErrorBody::Standard(StandardErrorBody::new(
            ErrorKind::Forbidden,
            "wrong password".to_owned(),
        )),
    ));
    assert_eq!(
        password_error("Failed", &refused).code,
        ErrorCode::Forbidden
    );
}
