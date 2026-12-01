use crate::Dart;
use serde::{Deserialize, Serialize};

/// Which of a room's or thread's two drafts is meant: the message being
/// written (new or reply), or the uncommitted edit of an earlier message.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize, Dart)]
#[serde(rename_all = "camelCase")]
pub enum ComposerDraftSlotData {
    #[default]
    Message,
    Edit,
}

/// A composer draft as exchanged with Dart in both directions.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize, Dart)]
#[serde(rename_all = "camelCase")]
#[dart(constants(empty = "ComposerDraft(plainText: '')"), equality)]
pub struct ComposerDraftData {
    pub plain_text: String,
    pub html_text: Option<String>,
    /// The message the draft replies to or edits; `None` for a new message.
    pub target: Option<ComposerDraftTargetData>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, Dart)]
#[serde(
    tag = "kind",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
#[dart(external = "models/composer_draft.dart")]
pub enum ComposerDraftTargetData {
    Reply { event_id: String },
    Edit { event_id: String },
}
