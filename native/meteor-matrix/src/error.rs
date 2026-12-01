//! What an operation fails with inside this crate.
//!
//! The DTO type [`HubError`] and the errors of the store, the network and the
//! crypto store all live in other crates, so no `From` between them can be
//! written here. [`OpError`] is this crate's own, takes each of them with `?`,
//! and becomes a [`HubError`] where a result leaves the crate.
//!
//! Which code and which words a failure gets is decided by the `From`
//! implementations here for what is reported as it is, and by [`Reported`]
//! for what is reported along with what was being done. An error of this
//! crate implements [`Reported`] next to its definition.

use crate::crypto::CryptoError;
use matrix_sdk_crypto::store::CryptoStoreError;
use meteor_dto::{ErrorCode, HubError};
use meteor_net::NetError;
use meteor_store::StoreError;
use std::fmt;
use tokio::task::JoinError;

/// A failed operation, as the user interface is told of it: the code picks
/// the localized sentence, the message is for "Show more error messages".
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OpError {
    pub code: ErrorCode,
    pub message: String,
}

pub type OpResult<T> = Result<T, OpError>;

impl OpError {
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

    /// A failure nothing more specific is known of.
    pub fn unknown(message: impl Into<String>) -> Self {
        Self::new(ErrorCode::Unknown, message)
    }

    /// The account the operation ran on has no session.
    pub(crate) fn not_logged_in() -> Self {
        Self::new(ErrorCode::SessionEnded, "Not logged in")
    }
}

impl fmt::Display for OpError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl From<OpError> for HubError {
    fn from(error: OpError) -> Self {
        Self::new(error.code, error.message)
    }
}

/// Of what `meteor-net` reports in the words of the user interface already,
/// such as a login.
impl From<HubError> for OpError {
    fn from(error: HubError) -> Self {
        Self::new(error.code, error.message)
    }
}

impl From<StoreError> for OpError {
    fn from(error: StoreError) -> Self {
        Self::unknown(error.to_string())
    }
}

impl From<CryptoError> for OpError {
    fn from(error: CryptoError) -> Self {
        Self::unknown(error.to_string())
    }
}

/// Blocking work that panicked or was torn down with the runtime.
impl From<JoinError> for OpError {
    fn from(error: JoinError) -> Self {
        Self::unknown(error.to_string())
    }
}

/// An error that is reported along with what was being done.
pub trait Reported {
    fn failed(&self, context: &str) -> OpError;
}

impl Reported for NetError {
    fn failed(&self, context: &str) -> OpError {
        self.to_hub(context).into()
    }
}

impl Reported for StoreError {
    fn failed(&self, context: &str) -> OpError {
        OpError::unknown(format!("{context}: {self}"))
    }
}

impl Reported for CryptoStoreError {
    fn failed(&self, context: &str) -> OpError {
        OpError::unknown(format!("{context}: {self}"))
    }
}

/// Says what was being done when a [`Reported`] came up.
pub trait Context<T> {
    fn context(self, context: &str) -> OpResult<T>;
}

impl<T, E: Reported> Context<T> for Result<T, E> {
    fn context(self, context: &str) -> OpResult<T> {
        self.map_err(|error| error.failed(context))
    }
}

#[cfg(test)]
mod tests {
    use super::{Context, OpError, Reported};
    use crate::crypto::{CryptoError, SecurityError};
    use crate::send::SendFailure;
    use matrix_sdk_crypto::{secret_storage::DecodeError, store::CryptoStoreError};
    use meteor_dto::{ErrorCode, HubError};
    use meteor_net::{NetError, TransportError};
    use meteor_store::StoreError;
    use std::io;

    fn reported<E>(error: E, context: &str) -> HubError
    where
        Result<(), E>: Context<()>,
    {
        match Err::<(), E>(error).context(context) {
            Ok(()) => unreachable!("an error stays one"),
            Err(error) => error.into(),
        }
    }

    fn taken<E>(error: E) -> HubError
    where
        OpError: From<E>,
    {
        let through_the_operator = || -> Result<(), OpError> { Err(error)? };
        match through_the_operator() {
            Ok(()) => unreachable!("an error stays one"),
            Err(error) => error.into(),
        }
    }

    #[test]
    fn a_hub_error_passes_through_as_it_is() {
        let error = HubError::new(ErrorCode::IncorrectPassword, "Login failed: no");
        assert_eq!(taken(error.clone()), error);
        let made = OpError::new(ErrorCode::AddressInUse, "Taken");
        assert_eq!(
            HubError::from(made),
            HubError::new(ErrorCode::AddressInUse, "Taken")
        );
    }

    #[test]
    fn the_constructors_say_what_those_of_the_hub_error_say() {
        let hub = |error: OpError| HubError::from(error);
        assert_eq!(hub(OpError::invalid("no")), HubError::invalid("no"));
        assert_eq!(hub(OpError::not_found("no")), HubError::not_found("no"));
        assert_eq!(
            hub(OpError::unknown("no")),
            HubError::new(ErrorCode::Unknown, "no")
        );
        assert_eq!(
            hub(OpError::not_logged_in()),
            HubError::new(ErrorCode::SessionEnded, "Not logged in")
        );
    }

    #[test]
    fn a_store_failure_is_unknown_in_its_own_words() {
        assert_eq!(
            taken(StoreError::Closed),
            HubError::new(ErrorCode::Unknown, "the store is closed")
        );
        assert_eq!(
            reported(StoreError::Missing, "Could not share"),
            HubError::new(
                ErrorCode::Unknown,
                "Could not share: the database does not exist"
            )
        );
    }

    #[test]
    fn a_request_failure_keeps_its_code_and_follows_what_was_being_done() {
        assert_eq!(
            reported(NetError::NotSignedIn, "Failed to invite user"),
            HubError::new(ErrorCode::Forbidden, "Failed to invite user: not signed in")
        );
        assert_eq!(
            reported(NetError::InvalidServerAddress, "Failed to join"),
            HubError::new(
                ErrorCode::InvalidServerAddress,
                "Failed to join: not a server name or homeserver URL"
            )
        );
        let slow = NetError::from(io::Error::new(io::ErrorKind::TimedOut, "slow disk"));
        assert_eq!(
            reported(slow.clone(), "Failed to load devices"),
            slow.to_hub("Failed to load devices")
        );
        assert_eq!(
            slow.to_hub("Failed to load devices").code,
            ErrorCode::Timeout
        );
    }

    /// The words of every error behind a failure follow it, which
    /// [`NetError::to_hub`] alone would agree with however they were joined.
    #[test]
    fn a_request_failure_is_followed_by_what_is_behind_it() {
        let unusable = reqwest::Client::new().get("no address").build();
        let Err(unusable) = unusable else {
            unreachable!("a request needs an address")
        };
        let unsent = NetError::Transport(TransportError::from(unusable));
        assert_eq!(
            reported(unsent, "Failed to load devices"),
            HubError::new(
                ErrorCode::Network,
                "Failed to load devices: builder error: relative URL without a base"
            )
        );
    }

    #[test]
    fn a_crypto_failure_is_unknown_in_its_own_words() {
        assert_eq!(
            taken(CryptoError::Closed),
            HubError::new(
                ErrorCode::Unknown,
                "the crypto store of this account was closed"
            )
        );
        assert_eq!(
            taken(CryptoError::Net(NetError::NotSignedIn)),
            HubError::new(ErrorCode::Unknown, "not signed in")
        );
    }

    #[test]
    fn a_crypto_store_failure_is_unknown_and_follows_what_was_being_done() {
        assert_eq!(
            reported(CryptoStoreError::UnpicklingError, "Failed to load device"),
            HubError::new(
                ErrorCode::Unknown,
                "Failed to load device: An object failed to be decrypted while unpickling"
            )
        );
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn blocking_work_that_did_not_finish_is_unknown_in_its_own_words() {
        let stopped = tokio::spawn(std::future::pending::<()>());
        stopped.abort();
        let Err(error) = stopped.await else {
            unreachable!("an aborted task does not finish")
        };
        let said = error.to_string();
        assert_eq!(taken(error), HubError::new(ErrorCode::Unknown, said));
    }

    #[test]
    fn a_security_failure_goes_by_the_request_behind_it() {
        let unreachable_server = SecurityError::from(NetError::NotSignedIn);
        assert_eq!(
            reported(unreachable_server, "Recovery failed"),
            HubError::new(ErrorCode::Forbidden, "Recovery failed: not signed in")
        );
        assert_eq!(
            reported(SecurityError::MissingBackupKey, "Failed to enable backup"),
            HubError::new(
                ErrorCode::Unknown,
                "Failed to enable backup: the backup key in secret storage is missing or unreadable"
            )
        );
    }

    #[test]
    fn a_recovery_key_that_is_none_is_invalid_whatever_was_being_done() {
        let mistyped = DecodeError::KeyLength(35, 3);
        let said = mistyped.to_string();
        let error = SecurityError::from(mistyped);
        assert_eq!(
            reported(error, "Recovery failed"),
            HubError::invalid(format!("Recovery key rejected: {said}"))
        );
    }

    #[test]
    fn a_send_failure_says_only_what_was_being_done() {
        let codes = [
            (SendFailure::Forbidden, ErrorCode::Forbidden),
            (SendFailure::NotJoined, ErrorCode::Forbidden),
            (SendFailure::TooLarge, ErrorCode::TooLarge),
            (SendFailure::FileChanged, ErrorCode::Invalid),
            (SendFailure::Encryption, ErrorCode::Unknown),
            (SendFailure::Refused, ErrorCode::Unknown),
            (
                SendFailure::VerifiedIdentityChanged(Vec::new()),
                ErrorCode::Unknown,
            ),
        ];
        for (failure, code) in codes {
            assert_eq!(
                HubError::from(failure.failed("Failed to send message")),
                HubError::new(code, "Failed to send message")
            );
        }
    }
}
