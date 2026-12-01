use crate::Dart;
use serde::Serialize;
use std::collections::BTreeMap;

/// The HTML of a message as a bubble lays it out, so that Dart renders it
/// without reading HTML. Offsets and lengths count UTF-16 code units, which
/// is what Dart indexes its strings by. What a field leaves out when it has
/// nothing to say keeps the many short messages small.
///
/// A room member chooses the HTML, so nothing here grows faster than the
/// HTML does: what many runs share, and what the parser copies from one
/// element to many, is in the tables of the document once, and the runs
/// point into them.
/// Mirrored by `MessageDocumentData` in `lib/models/message_document.dart`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(
    name = "MessageDocumentData",
    external = "models/message_document.dart"
)]
pub struct MessageDocumentData {
    /// A single text block unless the message has tables, `<details>` or
    /// quotes that need a widget of their own.
    pub blocks: Vec<MessageBlockData>,
    /// Each formatting a run of this document has, whichever block it is in.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub styles: Vec<MessageStyleData>,
    /// Each `<a>` that text of this document is in, with the ones around it.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub anchors: Vec<MessageAnchorData>,
    /// Each `href` and each language of a code block, once.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub strings: Vec<String>,
}

/// The document of an emote with room for its sender in front, which only
/// Dart knows how to word: the first block is text that starts with one
/// U+FFFC, and what Dart writes over it reads as if it had been in the HTML.
/// Mirrored by `MessageEmoteDocumentData` in
/// `lib/models/message_document.dart`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Dart)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
#[dart(
    name = "MessageEmoteDocumentData",
    external = "models/message_document.dart"
)]
pub struct MessageEmoteDocumentData {
    pub document: MessageDocumentData,
    /// Whether the message's own text goes on right behind the sender, in
    /// which case HTML makes one space of the white space where they meet.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub joins_text: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub enum MessageBlockData {
    Text(MessageMarkupData),
    Table(MessageTableData),
    Quote(Vec<MessageBlockData>),
    Details(MessageDetailsData),
}

/// Text drawn as one paragraph, with what applies to which part of it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageMarkupData {
    pub text: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub runs: Vec<MessageRunData>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub quotes: Vec<MessageRangeData>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub code_blocks: Vec<MessageCodeBlockData>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<MessageInlineImageData>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub spoilers: Vec<MessageSpoilerData>,
    /// The offsets of the empty lines `<hr>` dividers are painted on.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub rules: Vec<u32>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub scripts: Vec<MessageScriptData>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageRangeData {
    pub start: u32,
    pub end: u32,
}

/// Text with one formatting throughout, written as `[start, end, style]`
/// since a message has more of these than of anything else.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(into = "(u32, u32, u32)", from = "(u32, u32, u32)")]
pub struct MessageRunData {
    pub start: u32,
    pub end: u32,
    /// The index of its formatting in the document's `styles`.
    pub style: u32,
}

impl From<MessageRunData> for (u32, u32, u32) {
    fn from(run: MessageRunData) -> Self {
        (run.start, run.end, run.style)
    }
}

impl From<(u32, u32, u32)> for MessageRunData {
    fn from((start, end, style): (u32, u32, u32)) -> Self {
        Self { start, end, style }
    }
}

/// The formatting of a run.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageStyleData {
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub bold: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub italic: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub underline: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub strike: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub code: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub quote: bool,
    /// The index in the document's `anchors` of the innermost `<a>` around
    /// the text. Dart tells which of them mention a user and which it can
    /// open, as it also does for the links of plain text.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub anchor: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub heading_level: Option<u8>,
    /// The index of the spoiler in the block's `spoilers`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub spoiler: Option<u32>,
    /// Whether this is the "(reason)" shown in front of a spoiler.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub spoiler_label: bool,
    /// `data-mx-color` as `0xRRGGBB`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub color: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub background_color: Option<u32>,
    /// The index of the outermost `<sup>` or `<sub>` around the text.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub script: Option<u32>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub superscript: bool,
}

/// An `<a>` with the one it is in.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageAnchorData {
    /// The index of its `href` in the document's `strings`; none without.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub href: Option<u32>,
    /// The index of the `<a>` around this one, which comes before it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub outer: Option<u32>,
}

/// A `<pre>` block.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageCodeBlockData {
    pub start: u32,
    pub end: u32,
    /// The index in the document's `strings` of what its
    /// `<code class="language-…">` calls the language, when the block is
    /// nothing but the text of such an element.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<u32>,
}

/// An `<img>` with an `mxc://` source, which takes one U+FFFC in the text.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageInlineImageData {
    pub offset: u32,
    pub url: String,
    pub alt: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub is_emoticon: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub spoiler: Option<u32>,
}

/// The extent of a `data-mx-spoiler` span within its block.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageSpoilerData {
    pub index: u32,
    pub start: u32,
    pub end: u32,
    /// Empty when the sender gave none, and for the part of a spoiler that
    /// goes on in a later block.
    pub reason: String,
}

/// The text of a `<sup>` or `<sub>`, laid out as one raised or lowered piece.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageScriptData {
    pub index: u32,
    pub start: u32,
    pub end: u32,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub superscript: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageTableData {
    pub rows: Vec<Vec<MessageTableCellData>>,
    pub column_count: u32,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageTableCellData {
    pub markup: MessageMarkupData,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub is_header: bool,
    /// The column alignment of a Markdown table; none follows the text.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub align: Option<MessageCellAlignment>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub enum MessageCellAlignment {
    Left,
    Center,
    Right,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(serde::Deserialize))]
#[serde(rename_all = "camelCase")]
pub struct MessageDetailsData {
    /// Tells this `<details>` from the others of its message by its content,
    /// so that an edit which changes or adds one does not open the new one
    /// where an expanded one was.
    pub identity: String,
    /// `None` without a `<summary>` that has text.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub summary: Option<MessageMarkupData>,
    pub body: Vec<MessageBlockData>,
}

/// A node of message HTML as it is shown, for Dart to turn a message back
/// into what its composer edits: text is a string, an element an object.
/// Mirrored by `MessageHtmlNode` in `lib/models/message_html_node.dart`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(untagged)]
pub enum MessageHtmlNodeData {
    Text(String),
    Element(MessageHtmlElementData),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageHtmlElementData {
    pub name: String,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub attributes: BTreeMap<String, String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub children: Vec<MessageHtmlNodeData>,
}

/// What Dart turns a message back into the content of its composer from:
/// the nodes of its HTML, and the images its document shows.
/// Mirrored by `MessageHtmlContents` in `lib/models/message_html_node.dart`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageHtmlContentsData {
    pub nodes: Vec<MessageHtmlNodeData>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<MessageHtmlImageData>,
}

/// An `<img>` with an `mxc://` source.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageHtmlImageData {
    pub url: String,
    pub alt: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub is_emoticon: bool,
}
