//! Why something the user asked of backup, recovery or verification failed.

use super::{account_data::SetError, driver::CryptoError};
use crate::error::OpError;
use crate::error::Reported;
use matrix_sdk_crypto::{
    OlmError, SecretImportError, secret_storage::DecodeError, store::CryptoStoreError,
};
use meteor_dto::ErrorCode;
use meteor_net::NetError;
use ruma::events::secret::request::SecretName;

#[derive(Debug, thiserror::Error)]
pub enum SecurityError {
    #[error(transparent)]
    Crypto(#[from] CryptoError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error(transparent)]
    CanonicalJson(#[from] ruma::CanonicalJsonError),
    #[error(transparent)]
    Id(#[from] ruma::IdParseError),
    /// What the user typed is no key of this secret storage.
    #[error(transparent)]
    RecoveryKey(#[from] DecodeError),
    #[error("the account data holds no description of the secret storage key")]
    MissingKeyInfo,
    #[error("importing {name} failed: {reason}")]
    Import { name: SecretName, reason: String },
    /// Fetching a secret failed, which says nothing about the secret.
    #[error("fetching {name} failed: {source}")]
    Fetch {
        name: SecretName,
        #[source]
        source: Box<NetError>,
    },
    #[error("the backup key does not belong to the current backup")]
    InconsistentBackupKey,
    #[error("the backup key in secret storage is missing or unreadable")]
    MissingBackupKey,
    #[error("a backup exists on the server and enabling would not overwrite it")]
    BackupExistsOnServer,
    #[error("the backup stopped answering halfway")]
    BackupAnswerStalled,
}

impl From<NetError> for SecurityError {
    fn from(error: NetError) -> Self {
        Self::Crypto(error.into())
    }
}

impl From<CryptoStoreError> for SecurityError {
    fn from(error: CryptoStoreError) -> Self {
        Self::Crypto(error.into())
    }
}

impl From<OlmError> for SecurityError {
    fn from(error: OlmError) -> Self {
        Self::Crypto(error.into())
    }
}

impl From<SetError> for SecurityError {
    fn from(error: SetError) -> Self {
        match error {
            SetError::Json(error) => error.into(),
            SetError::Net(error) => error.into(),
        }
    }
}

impl From<SecretImportError> for SecurityError {
    fn from(error: SecretImportError) -> Self {
        match error {
            SecretImportError::Key { name, error } => Self::Import {
                name,
                reason: error.to_string(),
            },
            SecretImportError::MismatchedPublicKeys { name } => Self::Import {
                name,
                reason: "the private key does not match the public key on the server".to_owned(),
            },
            SecretImportError::Store(error) => error.into(),
        }
    }
}

/// For the user interface, whose words go by the code alone.
impl Reported for SecurityError {
    fn failed(&self, context: &str) -> OpError {
        if let Self::RecoveryKey(_) = self {
            return OpError::invalid(format!("Recovery key rejected: {self}"));
        }
        match self.net() {
            Some(error) => error.failed(context),
            None => OpError::new(ErrorCode::Unknown, format!("{context}: {self}")),
        }
    }
}

impl SecurityError {
    /// The server could not be reached or asked, so the same call can work
    /// later on.
    pub(crate) fn net(&self) -> Option<&NetError> {
        match self {
            Self::Crypto(CryptoError::Net(error)) => Some(error),
            Self::Fetch { source, .. } => Some(source),
            _ => None,
        }
    }
}
