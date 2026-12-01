//! The cards that show what a web page a message links to is about.

use crate::Dart;
use serde::Serialize;

/// What a card shows of one web page: what the homeserver read of it, or
/// what the sender's client bundled with the message (MSC4095).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkPreviewData {
    /// The address in the message, which the card opens.
    pub url: String,
    pub title: Option<String>,
    pub description: Option<String>,
    pub site_name: Option<String>,
    /// The picture of the page as the JSON of a media source, like the
    /// sources of images in messages.
    pub image_source: Option<String>,
    pub image_width: Option<u32>,
    pub image_height: Option<u32>,
}

/// What the homeserver answered about a page, and how long the answer holds.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Dart)]
#[serde(rename_all = "camelCase")]
pub struct LinkPreviewAnswerData {
    pub preview: Option<LinkPreviewData>,
    /// When the page is to be asked about again, in milliseconds since the
    /// Unix epoch; `None` where the answer is not to be kept, as from a
    /// server without previews, which may gain them.
    #[dart(reads_as = "DateTime")]
    pub fresh_until: Option<u64>,
}
