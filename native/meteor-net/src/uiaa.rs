//! Answers a homeserver's user-interactive authentication (UIAA) challenge
//! with the account password, and tells what it means when the homeserver
//! challenges the answer again.

use crate::error::NetError;
use meteor_dto::{ErrorCode, HubError};
use ruma::{
    UserId,
    api::{
        client::uiaa::{
            AuthData, AuthType, MatrixUserIdentifier, Password, UiaaInfo, UserIdentifier,
        },
        error::ErrorKind,
    },
};

/// Whether the server offers a UIAA flow that the account password alone can
/// complete.
pub fn supports_password_auth(info: &UiaaInfo) -> bool {
    info.flows
        .iter()
        .any(|flow| flow.stages.iter().all(|stage| *stage == AuthType::Password))
}

/// The password stage answering `info`, the challenge whose session it
/// continues.
pub fn password_auth(user_id: &UserId, info: &UiaaInfo, password: String) -> AuthData {
    let mut auth = Password::new(
        UserIdentifier::Matrix(MatrixUserIdentifier::new(user_id.to_string())),
        password,
    );
    auth.session = info.session.clone();
    AuthData::Password(auth)
}

/// Why a request that carried the password failed.
#[derive(Debug)]
pub enum PasswordFailure {
    /// The homeserver turned the password down; its new challenge is the one
    /// to answer with the next attempt.
    Incorrect(UiaaInfo),
    /// Anything else, such as a stage after the password that Meteor cannot
    /// complete, which no other password would get past.
    Other(HubError),
}

impl PasswordFailure {
    /// `context` describes what the request was for, as in
    /// [`NetError::to_hub`]. The spec has a stage that failed report its error
    /// in the new challenge, `M_FORBIDDEN` for a wrong password; a challenge
    /// without one asks for more stages instead.
    pub fn of(context: &str, error: &NetError) -> Self {
        let Some(challenge) = error.uiaa() else {
            return Self::Other(error.to_hub(context));
        };
        match &challenge.auth_error {
            Some(auth_error) if auth_error.kind == ErrorKind::Forbidden => {
                Self::Incorrect(challenge.clone())
            }
            Some(_) => Self::Other(error.to_hub(context)),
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

    pub fn into_error(self, context: &str) -> HubError {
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
pub fn password_error(context: &str, error: &NetError) -> HubError {
    PasswordFailure::of(context, error).into_error(context)
}

#[cfg(test)]
#[path = "uiaa_tests.rs"]
mod tests;
