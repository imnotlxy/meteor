use crate::MessageDocumentData;
use serde::Serialize;

/// Every version of an edited message: the edits newest first by their
/// server timestamp, then the original.
/// Mirrored by `MessageEditHistory` in `lib/models/message_edit_history.dart`.
#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageEditHistoryData {
    pub versions: Vec<MessageVersionData>,
}

/// One version of a message: the original event or one of its `m.replace`
/// edits, with the text the timeline would show for it.
#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageVersionData {
    pub event_id: String,
    pub timestamp_millis: u64,
    /// The body, or the caption of a media message; empty when undecryptable.
    pub body: String,
    pub formatted_body: Option<String>,
    /// What is laid out of `formatted_body`, as for a timeline message.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub document: Option<MessageDocumentData>,
    pub is_unable_to_decrypt: bool,
    /// The version the timeline item shows. At most one version has it, and
    /// none while the item shows an edit that is still being sent.
    pub is_current: bool,
}
