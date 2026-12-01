use crate::Dart;
use crate::ErrorCode;
use serde::Serialize;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum TransferDirection {
    Upload,
    Download,
}

/// Where a transfer stands. Only [`TransferPhase::Completed`] means the
/// message was sent or the file saved.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum TransferPhase {
    /// Waiting in the send queue or behind other large uploads, or about to
    /// start downloading.
    Preparing,
    /// Encrypting the whole file before its upload; reports no progress.
    Encrypting,
    Uploading,
    /// The media is uploaded and the event that refers to it is being sent.
    Sending,
    Downloading,
    Decrypting,
    /// Writing the finished file to where the user chose to save it.
    Saving,
    Completed,
    Failed,
    Cancelled,
}

impl TransferPhase {
    pub fn is_final(self) -> bool {
        matches!(self, Self::Completed | Self::Cancelled)
    }

    pub fn is_active(self) -> bool {
        !matches!(self, Self::Completed | Self::Failed | Self::Cancelled)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(unknown = "Unknown")]
pub enum TransferFailure {
    Network,
    Timeout,
    RateLimited,
    Forbidden,
    /// The server no longer accepts the session, even after a token refresh.
    SignedOut,
    NotFound,
    TooLarge,
    Server,
    /// The server does not offer what the transfer needs.
    Unsupported,
    /// The server turned the request down as malformed.
    Invalid,
    /// The download did not match the hashes of its encrypted file.
    Decryption,
    /// The chosen location refused the file, e.g. a revoked portal grant.
    SaveDenied,
    StorageFull,
    /// The file to upload changed or disappeared after it was picked.
    FileChanged,
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct TransferData {
    pub id: String,
    pub direction: TransferDirection,
    pub room_id: String,
    /// The local echo an upload belongs to.
    pub transaction_id: Option<String>,
    /// The media source a download was started with, verbatim.
    pub media_source: Option<String>,
    pub file_name: String,
    pub phase: TransferPhase,
    #[dart(default = "0")]
    pub transferred_bytes: u64,
    /// `None` while the size is unknown.
    pub total_bytes: Option<u64>,
    pub failure: Option<TransferFailure>,
    /// The raw error, only shown when verbose errors are enabled.
    pub error_message: Option<String>,
    /// A failed upload the send queue resumes on its own.
    #[dart(default = "false")]
    pub retries_automatically: bool,
    #[dart(default = "false")]
    pub can_cancel: bool,
    #[dart(default = "false")]
    pub can_retry: bool,
}

/// Every code a transfer can fail with keeps its own failure, so the code
/// comes back unchanged through [`ErrorCode::from`]. A rejected password has
/// no place in a transfer and only ever means the server refused it, and
/// neither have a login of an account already signed in or of a server that
/// insists on refresh tokens, a folder name, a room address, what is learned
/// about a server before signing in to it, or an image refused before it
/// became a transfer.
impl From<ErrorCode> for TransferFailure {
    fn from(code: ErrorCode) -> Self {
        match code {
            ErrorCode::Network => Self::Network,
            ErrorCode::Timeout => Self::Timeout,
            ErrorCode::RateLimited => Self::RateLimited,
            ErrorCode::Forbidden | ErrorCode::IncorrectPassword => Self::Forbidden,
            ErrorCode::NotFound => Self::NotFound,
            ErrorCode::TooLarge => Self::TooLarge,
            ErrorCode::StorageFull => Self::StorageFull,
            ErrorCode::Server => Self::Server,
            ErrorCode::SessionEnded => Self::SignedOut,
            ErrorCode::Unsupported => Self::Unsupported,
            ErrorCode::Invalid
            | ErrorCode::UserDeactivated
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
            | ErrorCode::InsecureDiscovery => Self::Invalid,
            ErrorCode::SyncKeepsFailing
            | ErrorCode::AccountInUse
            | ErrorCode::NotPorted
            | ErrorCode::Unknown => Self::Unknown,
        }
    }
}

/// The failures that only happen around a transfer take the code that tells
/// the user most: an encrypted file that does not match its hashes is the
/// server's answer gone wrong, and a refused location is a refusal.
impl From<TransferFailure> for ErrorCode {
    fn from(failure: TransferFailure) -> Self {
        match failure {
            TransferFailure::Network => Self::Network,
            TransferFailure::Timeout => Self::Timeout,
            TransferFailure::RateLimited => Self::RateLimited,
            TransferFailure::Forbidden | TransferFailure::SaveDenied => Self::Forbidden,
            TransferFailure::SignedOut => Self::SessionEnded,
            TransferFailure::NotFound => Self::NotFound,
            TransferFailure::TooLarge => Self::TooLarge,
            TransferFailure::Server | TransferFailure::Decryption => Self::Server,
            TransferFailure::Unsupported => Self::Unsupported,
            TransferFailure::Invalid | TransferFailure::FileChanged => Self::Invalid,
            TransferFailure::StorageFull => Self::StorageFull,
            TransferFailure::Unknown => Self::Unknown,
        }
    }
}
