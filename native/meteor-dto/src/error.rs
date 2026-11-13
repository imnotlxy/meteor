//! Errors returned to Dart: a machine-readable [`ErrorCode`] that the UI turns
//! into a localized sentence, plus the raw English message, which Dart only
//! shows when the user opted into "Show more error messages".

use serde::{Deserialize, Serialize};
use std::fmt;

/// Broad failure categories. Mirrored by `HubErrorCode` in
/// `lib/services/native/hub.dart`, but for [`ErrorCode::NotPorted`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ErrorCode {
    /// The homeserver could not be reached.
    Network,
    Timeout,
    RateLimited,
    /// Missing permission, or the session is no longer valid.
    Forbidden,
    /// The session the command was issued in was signed out or replaced by
    /// another account's: there is nothing left to tell the user about it.
    SessionEnded,
    NotFound,
    /// The upload exceeds the homeserver's size limit.
    TooLarge,
    /// The disk has no room left for what was to be written.
    StorageFull,
    /// The homeserver lacks a feature Meteor needs (e.g. sliding sync).
    Unsupported,
    /// The homeserver failed (5xx) or answered with something unreadable.
    Server,
    /// Bad local input, or a request the homeserver rejected as invalid.
    Invalid,
    /// The homeserver turned down the account password a request carried.
    IncorrectPassword,
    /// A login was turned down because the server deactivated the account.
    UserDeactivated,
    /// A login was turned down because the server locked the account.
    UserLocked,
    /// The user turned a login down in the browser.
    LoginCancelled,
    /// Whoever issued the command no longer wants its answer.
    Cancelled,
    /// A login signed in to an account the app is already signed in to.
    AccountExists,
    /// The account is open already, usually in another running process.
    AccountInUse,
    /// The homeserver issued a refresh token for a password login, which
    /// Meteor does not support.
    RefreshTokensRequired,
    /// The account's session can't start again; only a new login brings the
    /// account back.
    NeedsSignIn,
    /// A login meant to bring an account back ended up in another one.
    WrongAccount,
    /// Another room folder already goes by the name a save asked for.
    FolderExists,
    /// An image cannot be sent without its metadata, such as the place it was
    /// taken at, unless the user chooses to send the original.
    MetadataNotRemovable,
    /// The room address a request asked for belongs to another room.
    AddressInUse,
    /// What the user entered cannot be a server name or homeserver URL.
    InvalidServerAddress,
    /// The name of the server does not resolve.
    ServerNotFound,
    /// A server answered at the address, but not as a Matrix homeserver.
    NotMatrixServer,
    /// A server name looked up over HTTPS names a homeserver without it,
    /// where nobody can be asked whether that will do.
    InsecureDiscovery,
    /// The homeserver answers, yet its sync requests keep failing.
    SyncKeepsFailing,
    /// No handler answers to the command: it has not been ported to the new
    /// stack yet, or it does not exist. Dart has no such code and reads it as
    /// `unknown`; tools on the command protocol tell it apart.
    NotPorted,
    /// Also what a code from a newer build reads as, so that a failure stays
    /// readable and keeps its request id.
    #[serde(other)]
    Unknown,
}

impl ErrorCode {
    #[cfg(test)]
    pub(crate) const ALL: [Self; 31] = [
        Self::Network,
        Self::Timeout,
        Self::RateLimited,
        Self::Forbidden,
        Self::SessionEnded,
        Self::NotFound,
        Self::TooLarge,
        Self::StorageFull,
        Self::Unsupported,
        Self::Server,
        Self::Invalid,
        Self::IncorrectPassword,
        Self::UserDeactivated,
        Self::UserLocked,
        Self::LoginCancelled,
        Self::Cancelled,
        Self::AccountExists,
        Self::AccountInUse,
        Self::RefreshTokensRequired,
        Self::NeedsSignIn,
        Self::WrongAccount,
        Self::FolderExists,
        Self::MetadataNotRemovable,
        Self::AddressInUse,
        Self::InvalidServerAddress,
        Self::ServerNotFound,
        Self::NotMatrixServer,
        Self::InsecureDiscovery,
        Self::SyncKeepsFailing,
        Self::NotPorted,
        Self::Unknown,
    ];

    /// The name Dart's `HubErrorCode` knows the code by.
    pub fn wire_name(self) -> String {
        match serde_json::to_value(self) {
            Ok(serde_json::Value::String(name)) => name,
            other => unreachable!("a unit variant serializes to its name, not {other:?}"),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HubError {
    pub code: ErrorCode,
    pub message: String,
}

pub type HubResult<T> = Result<T, HubError>;

impl HubError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::Invalid, message)
    }

    pub fn not_found(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::NotFound, message)
    }
}

impl fmt::Display for HubError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.message)
    }
}

#[cfg(test)]
mod tests {
    use super::ErrorCode;

    /// The names `HubErrorCode` in `lib/services/native/hub.dart` parses, and
    /// `notPorted`, which only the command protocol reads.
    #[test]
    fn wire_names_match_dart() {
        let names = ErrorCode::ALL.map(ErrorCode::wire_name);
        assert_eq!(
            names,
            [
                "network",
                "timeout",
                "rateLimited",
                "forbidden",
                "sessionEnded",
                "notFound",
                "tooLarge",
                "storageFull",
                "unsupported",
                "server",
                "invalid",
                "incorrectPassword",
                "userDeactivated",
                "userLocked",
                "loginCancelled",
                "cancelled",
                "accountExists",
                "accountInUse",
                "refreshTokensRequired",
                "needsSignIn",
                "wrongAccount",
                "folderExists",
                "metadataNotRemovable",
                "addressInUse",
                "invalidServerAddress",
                "serverNotFound",
                "notMatrixServer",
                "insecureDiscovery",
                "syncKeepsFailing",
                "notPorted",
                "unknown",
            ]
        );
    }

    #[test]
    fn a_failed_transfer_keeps_the_code_it_failed_with() {
        for code in ErrorCode::ALL {
            let kept = ErrorCode::from(crate::TransferFailure::from(code));
            let expected = match code {
                ErrorCode::IncorrectPassword => ErrorCode::Forbidden,
                ErrorCode::UserDeactivated
                | ErrorCode::UserLocked
                | ErrorCode::LoginCancelled
                | ErrorCode::Cancelled
                | ErrorCode::AccountExists
                | ErrorCode::RefreshTokensRequired
                | ErrorCode::NeedsSignIn
                | ErrorCode::WrongAccount
                | ErrorCode::FolderExists
                | ErrorCode::MetadataNotRemovable
                | ErrorCode::AddressInUse
                | ErrorCode::InvalidServerAddress
                | ErrorCode::ServerNotFound
                | ErrorCode::NotMatrixServer
                | ErrorCode::InsecureDiscovery => ErrorCode::Invalid,
                ErrorCode::SyncKeepsFailing | ErrorCode::AccountInUse | ErrorCode::NotPorted => {
                    ErrorCode::Unknown
                }
                code => code,
            };
            assert_eq!(kept, expected, "{code:?}");
        }
    }
}

/// A running command failed for now and is trying again: what its caller shows
/// until the answer comes.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandTroubleData {
    pub request_id: u64,
    pub error_code: String,
    pub message: String,
}
