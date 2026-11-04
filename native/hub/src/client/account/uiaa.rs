//! Answers a homeserver's user-interactive authentication (UIAA) challenge
//! with the account password, and tells what it means when the homeserver
//! challenges the answer again.

use matrix_sdk::{
    Client, HttpError,
    ruma::api::{
        client::uiaa::{
            AuthData, AuthType, MatrixUserIdentifier, Password, UiaaInfo, UserIdentifier,
        },
        error::ErrorKind,
    },
};
use std::error::Error as StdError;

use crate::client::session::lifecycle::own_user_id;
use crate::error::{ErrorCode, HubError, HubResult, find_in_chain};

/// Whether the server offers a UIAA flow that the account password alone can
/// complete.
pub(in crate::client) fn supports_password_auth(info: &UiaaInfo) -> bool {
    info.flows
        .iter()
        .any(|flow| flow.stages.iter().all(|stage| *stage == AuthType::Password))
}

/// The password stage answering `info`, the challenge whose session it
/// continues.
pub(in crate::client) fn password_auth(
    client: &Client,
    info: &UiaaInfo,
    password: String,
) -> HubResult<AuthData> {
    let mut auth = Password::new(
        UserIdentifier::Matrix(MatrixUserIdentifier::new(own_user_id(client)?.to_string())),
        password,
    );
    auth.session = info.session.clone();
    Ok(AuthData::Password(auth))
}

/// The UIAA challenge a failed request was answered with.
pub(in crate::client) fn challenge_in<'a>(
    error: &'a (dyn StdError + 'static),
) -> Option<&'a UiaaInfo> {
    find_in_chain(error, |cause| {
        cause
            .downcast_ref::<HttpError>()
            .and_then(HttpError::as_uiaa_response)
    })
}

/// Why a request that carried the password failed.
#[derive(Debug)]
pub(in crate::client) enum PasswordFailure {
    /// The homeserver turned the password down; its new challenge is the one
    /// to answer with the next attempt.
    Incorrect(UiaaInfo),
    /// Anything else, such as a stage after the password that Meteor cannot
    /// complete, which no other password would get past.
    Other(HubError),
}

impl PasswordFailure {
    /// `context` describes what the request was for, as in
    /// [`HubError::sdk`]. The spec has a stage that failed report its error
    /// in the new challenge, `M_FORBIDDEN` for a wrong password; a challenge
    /// without one asks for more stages instead.
    pub(in crate::client) fn of<E: StdError + 'static>(context: &str, error: &E) -> Self {
        let Some(challenge) = challenge_in(error) else {
            return Self::Other(HubError::sdk(context, error));
        };
        match &challenge.auth_error {
            Some(auth_error) if auth_error.kind == ErrorKind::Forbidden => {
                Self::Incorrect(challenge.clone())
            }
            Some(_) => Self::Other(HubError::sdk(context, error)),
            None => Self::Other(HubError::new(
                ErrorCode::Unsupported,
                format!(
                    "{context}: the homeserver asks for more than the password, \
                     which Meteor cannot provide (completed stages: {:?})",
                    challenge.completed
                ),
            )),
        }
    }

    pub(in crate::client) fn into_error(self, context: &str) -> HubError {
        match self {
            Self::Incorrect(_) => HubError::new(
                ErrorCode::IncorrectPassword,
                format!("{context}: the homeserver rejected the password"),
            ),
            Self::Other(error) => error,
        }
    }
}

/// The error of a request that carried the password.
pub(in crate::client) fn password_error<E: StdError + 'static>(
    context: &str,
    error: &E,
) -> HubError {
    PasswordFailure::of(context, error).into_error(context)
}

#[cfg(test)]
mod tests {
    use super::{PasswordFailure, password_error, supports_password_auth};
    use crate::error::ErrorCode;
    use matrix_sdk::{
        HttpError,
        reqwest::StatusCode,
        ruma::api::{
            client::uiaa::{AuthFlow, AuthType, UiaaInfo, UiaaResponse},
            error::{
                Error as ApiError, ErrorBody, ErrorKind, FromHttpResponseError,
                LimitExceededErrorData, StandardErrorBody,
            },
        },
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

    fn challenge(auth_error: Option<ErrorKind>, completed: Vec<AuthType>) -> matrix_sdk::Error {
        let mut info = UiaaInfo::new(vec![AuthFlow::new(vec![
            AuthType::Password,
            AuthType::EmailIdentity,
        ])]);
        info.session = Some("uiaa-session".to_owned());
        info.completed = completed;
        info.auth_error = auth_error.map(|kind| StandardErrorBody::new(kind, "message".to_owned()));
        let response = FromHttpResponseError::Server(UiaaResponse::AuthResponse(info));
        matrix_sdk::Error::from(HttpError::from(response))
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

        let refused = matrix_sdk::Error::from(HttpError::from(FromHttpResponseError::Server(
            UiaaResponse::MatrixError(ApiError::new(
                StatusCode::FORBIDDEN,
                ErrorBody::Standard(StandardErrorBody::new(
                    ErrorKind::Forbidden,
                    "message".to_owned(),
                )),
            )),
        )));
        assert_eq!(
            password_error("Failed", &refused).code,
            ErrorCode::Forbidden
        );
    }
}
