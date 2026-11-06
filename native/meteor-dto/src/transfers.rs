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

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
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

#[derive(Clone, Debug, PartialEq, Serialize)]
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
    pub transferred_bytes: u64,
    /// `None` while the size is unknown.
    pub total_bytes: Option<u64>,
    pub failure: Option<TransferFailure>,
    /// The raw error, only shown when verbose errors are enabled.
    pub error_message: Option<String>,
    /// A failed upload the send queue resumes on its own.
    pub retries_automatically: bool,
    pub can_cancel: bool,
    pub can_retry: bool,
}
