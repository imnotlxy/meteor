//! The HTML shown for a timeline message.
//!
//! Sanitizing unwraps elements the Matrix spec does not allow, which keeps
//! their text: the source of a `<script>` or `<style>` would show up as
//! message text, so such elements go along with their content.

use crate::reply_quote::without_plain_reply_quote;
use crate::{
    document::{emote_document_of_shown_html, message_document},
    html_budget,
    spoilers::{may_hide_spoiler, spoiler_fallback},
};
use meteor_dto::{MessageDocumentData, MessageEmoteDocumentData};
use ruma::{
    events::room::message::{FormattedBody, MessageFormat, MessageType},
    html::{
        Html, HtmlSanitizerMode, ListBehavior, NodeData, PropertiesNames, RemoveReplyFallback,
        SanitizerConfig, StrTendril,
    },
};
use std::sync::Arc;

/// Elements whose content is code or metadata rather than message text.
const CONTENT_FREE_ELEMENTS: [&str; 10] = [
    "script", "style", "textarea", "title", "iframe", "noscript", "noembed", "noframes", "xmp",
    "template",
];

/// Keeps the deprecated tags and attributes old clients still send.
const SANITIZER_MODE: HtmlSanitizerMode = HtmlSanitizerMode::Compat;

/// The spec allows no attributes on table cells, but the column alignment of
/// a Markdown table only travels in `align`, which this and other clients
/// render from GFM tables.
const TABLE_CELL_ATTRIBUTES: [PropertiesNames<'static>; 2] = [
    PropertiesNames {
        parent: "th",
        properties: &["align"],
    },
    PropertiesNames {
        parent: "td",
        properties: &["align"],
    },
];

/// [body] as HTML that shows the same text.
pub fn plain_text_html(body: &str) -> String {
    body.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('\n', "<br/>")
}

/// Whether [html], as it will be shown, is only [plain_text_html] of [body],
/// possibly serialized again by the sanitizer. Edits carry such HTML for other
/// clients.
/// Shown as HTML here, it would lose what the plain path keeps: repeated
/// spaces and links detected in the text.
pub fn is_plain_text_html(html: &str, body: &str) -> bool {
    html.replace("<br>", "<br/>").replace("&nbsp;", "\u{a0}") == plain_text_html(body)
}

/// HTML as a message bubble shows it, with the document Dart lays out.
#[derive(Clone, Debug, PartialEq)]
pub struct ShownHtml {
    pub html: String,
    pub document: MessageDocumentData,
}

/// [raw] as a message bubble shows it, or `None` when it is over the
/// [`html_budget`] and the plain body is shown instead.
pub fn sanitized_message_html(raw: &str, reply_fallback: RemoveReplyFallback) -> Option<String> {
    sanitized(raw, reply_fallback).map(|(html, _)| html)
}

/// [`sanitized_message_html`] with its document, which is read off the tree
/// that says whether the HTML is within the budget.
pub fn shown_message_html(raw: &str, reply_fallback: RemoveReplyFallback) -> Option<ShownHtml> {
    sanitized(raw, reply_fallback).map(|(html, shown)| ShownHtml {
        html,
        document: message_document(&shown),
    })
}

/// The sanitized HTML and the tree it parses to.
fn sanitized(raw: &str, reply_fallback: RemoveReplyFallback) -> Option<(String, Html)> {
    let mut config = SanitizerConfig::with_mode(SANITIZER_MODE)
        .remove_elements(CONTENT_FREE_ELEMENTS)
        .allow_attributes(TABLE_CELL_ATTRIBUTES, ListBehavior::Add);
    if reply_fallback == RemoveReplyFallback::Yes {
        config = config.remove_reply_fallback();
    }
    let html = html_budget::parse(raw)?;
    html.sanitize_with(&config);
    keep_known_table_cell_alignments(&html);
    // What is shown is parsed again, and is not the HTML that was measured:
    // serializing escapes and closes what was left open, and an element that
    // is gone no longer keeps the formatting around it out of what it held.
    let html = html.to_string();
    let shown = html_budget::parse(&html)?;
    Some((html, shown))
}

/// Leaves the `align` of table cells only when it is one a Markdown table
/// gives, written the one way, as the sanitizer lets any value through.
fn keep_known_table_cell_alignments(html: &Html) {
    let mut pending: Vec<_> = html.children().collect();
    while let Some(node) = pending.pop() {
        pending.extend(node.children());
        let NodeData::Element(element) = node.data() else {
            continue;
        };
        if !matches!(&*element.name.local, "td" | "th") {
            continue;
        }
        let mut attrs = element.attrs.borrow_mut();
        let Some(align) = attrs
            .iter()
            .find(|attr| &*attr.name.local == "align")
            .cloned()
        else {
            continue;
        };
        attrs.remove(&align);
        let value = align.value.trim().to_ascii_lowercase();
        if matches!(value.as_str(), "left" | "center" | "right") {
            attrs.insert(ruma::html::Attribute {
                value: StrTendril::from(value),
                ..align
            });
        }
    }
}

/// What is shown of a text sent as `body` and `raw_html`: the sanitized HTML,
/// or only the body when the HTML is over the [`html_budget`]. Nothing read
/// which text such HTML hides in spoilers, so a body that may repeat it
/// becomes the spoiler fallback.
pub fn shown_body_and_html(
    body: &str,
    raw_html: &str,
    reply_fallback: RemoveReplyFallback,
) -> (String, Option<String>) {
    let shown = sanitized_message_html(raw_html, reply_fallback);
    (shown_body(body, raw_html, shown.is_some()), shown)
}

/// [`shown_body_and_html`] with the document of the HTML.
pub fn shown_body_and_document(
    body: &str,
    raw_html: &str,
    reply_fallback: RemoveReplyFallback,
) -> (String, Option<ShownHtml>) {
    let shown = shown_message_html(raw_html, reply_fallback);
    (shown_body(body, raw_html, shown.is_some()), shown)
}

fn shown_body(body: &str, raw_html: &str, html_is_shown: bool) -> String {
    if !html_is_shown && may_hide_spoiler(raw_html) {
        spoiler_fallback(None)
    } else {
        body.to_owned()
    }
}

/// The documents of the HTML a message is left with, shared by every
/// projection of its item.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ShownDocuments {
    /// None without HTML.
    pub document: Option<Arc<MessageDocumentData>>,
    /// The document of an emote with room for its sender, which Dart words:
    /// what puts text in front of HTML has to read the HTML again, and Dart
    /// reads none.
    pub emote: Option<Arc<MessageEmoteDocumentData>>,
}

/// Makes `msgtype` what a bubble shows: its HTML sanitized, or gone when it
/// is over the [`html_budget`], and without the reply fallback of a message
/// that is a reply. Returns the documents of the HTML it is left with.
pub fn sanitize_msgtype(
    msgtype: &mut MessageType,
    reply_fallback: RemoveReplyFallback,
) -> ShownDocuments {
    let is_emote = matches!(msgtype, MessageType::Emote(_));
    // The spec has reply fallbacks in the body of these alone.
    let (formatted, body, body_has_reply_fallback) = match msgtype {
        MessageType::Text(text) => (&mut text.formatted, &mut text.body, true),
        MessageType::Notice(notice) => (&mut notice.formatted, &mut notice.body, true),
        MessageType::Emote(emote) => (&mut emote.formatted, &mut emote.body, true),
        MessageType::Image(image) => (&mut image.formatted, &mut image.body, false),
        MessageType::Video(video) => (&mut video.formatted, &mut video.body, false),
        MessageType::Audio(audio) => (&mut audio.formatted, &mut audio.body, false),
        MessageType::File(file) => (&mut file.formatted, &mut file.body, false),
        _ => return ShownDocuments::default(),
    };
    let mut documents = ShownDocuments::default();
    if let Some(html) = formatted
        .as_ref()
        .filter(|formatted| formatted.format == MessageFormat::Html)
    {
        let (shown_body, shown) = shown_body_and_document(body, &html.body, reply_fallback);
        *body = shown_body;
        *formatted = shown.map(|shown| {
            documents.emote = is_emote
                .then(|| emote_document_of_shown_html(&shown.html))
                .flatten()
                .map(Arc::new);
            documents.document = Some(Arc::new(shown.document));
            FormattedBody::html(shown.html)
        });
    }
    if body_has_reply_fallback && reply_fallback == RemoveReplyFallback::Yes {
        *body = without_plain_reply_quote(body).to_owned();
    }
    documents
}

#[cfg(test)]
mod tests {
    use super::*;
    use ruma::html::sanitize_html;

    fn unwrapped(raw: &str) -> String {
        sanitize_html(raw, SANITIZER_MODE, RemoveReplyFallback::No)
    }

    #[test]
    fn plain_text_is_escaped_for_html() {
        assert_eq!(
            plain_text_html("a < b && c > d\n\"e\""),
            "a &lt; b &amp;&amp; c &gt; d<br/>\"e\""
        );
    }

    #[test]
    fn plain_text_html_is_recognized_after_sanitizing() {
        let body = "1 < 2 & 3\nhttps://example.org  it's\u{a0}\"x\"";
        let html = plain_text_html(body);

        assert!(is_plain_text_html(&html, body));
        assert!(is_plain_text_html(&unwrapped(&html), body));
    }

    #[test]
    fn html_with_formatting_is_more_than_plain_text() {
        assert!(!is_plain_text_html("<b>bold</b>", "bold"));
        assert!(!is_plain_text_html("&lt;b&gt;", "<b>x"));
    }

    #[test]
    fn script_and_style_are_dropped_with_their_content() {
        let raw = "<p>a<script>alert(1)</script><STYLE>p{color:red}</STYLE>b</p>";
        assert!(unwrapped(raw).contains("alert(1)"));

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::No).as_deref(),
            Some("<p>ab</p>")
        );
    }

    #[test]
    fn table_cells_keep_their_alignment_and_nothing_else() {
        let raw = "<table><tr><th align=\"right\" style=\"color:red\">a</th>\
                   <td align=\"center\" onclick=\"x\">b</td></tr></table>";

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::No).as_deref(),
            Some(
                "<table><tbody><tr><th align=\"right\">a</th>\
                 <td align=\"center\">b</td></tr></tbody></table>"
            )
        );
    }

    #[test]
    fn table_cells_keep_only_the_alignments_of_markdown_tables() {
        let raw = "<table><tr><th align=\" Right \">a</th><th align=\"CENTER\">b</th>\
                   <td align=\"justify\">c</td><td align=\"left;color:red\">d</td>\
                   <td align=\"\">e</td></tr></table>";

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::No).as_deref(),
            Some(
                "<table><tbody><tr><th align=\"right\">a</th><th align=\"center\">b</th>\
                 <td>c</td><td>d</td><td>e</td></tr></tbody></table>"
            )
        );
    }

    #[test]
    fn only_table_cells_keep_an_alignment() {
        let raw = "<p align=\"right\">a</p><div align=\"center\">b</div>\
                   <table align=\"left\"><tr align=\"left\"><td>c</td></tr></table>";

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::No).as_deref(),
            Some("<p>a</p><div>b</div><table><tbody><tr><td>c</td></tr></tbody></table>")
        );
    }

    #[test]
    fn a_removed_reply_fallback_stays_removed() {
        let raw = "<mx-reply><blockquote>quoted</blockquote></mx-reply>answer<script>x</script>";

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::Yes).as_deref(),
            Some("answer")
        );
    }

    #[test]
    fn html_over_budget_is_not_shown() {
        let raw = "<blockquote>".repeat(html_budget::MAX_DEPTH + 1);

        assert_eq!(sanitized_message_html(&raw, RemoveReplyFallback::No), None);
    }

    #[test]
    fn html_that_serializes_longer_than_the_budget_is_not_shown() {
        let raw = "&".repeat(html_budget::MAX_BYTES / 2);
        assert!(html_budget::parse(&raw).is_some());

        assert_eq!(sanitized_message_html(&raw, RemoveReplyFallback::No), None);
    }

    #[test]
    fn a_message_whose_html_is_over_budget_keeps_its_plain_body() {
        let mut msgtype = MessageType::text_html(
            "> <@alice:localhost> quoted\n\nanswer",
            "<div>".repeat(html_budget::MAX_BYTES / "<div>".len()),
        );

        sanitize_msgtype(&mut msgtype, RemoveReplyFallback::Yes);

        let MessageType::Text(text) = msgtype else {
            panic!("a text message");
        };
        assert!(text.formatted.is_none());
        assert_eq!(text.body, "answer");
    }

    #[test]
    fn a_caption_whose_html_is_over_budget_keeps_its_plain_body() {
        let mut image = ruma::events::room::message::ImageMessageEventContent::plain(
            "a cat".to_owned(),
            ruma::owned_mxc_uri!("mxc://localhost/cat"),
        );
        image.formatted = Some(FormattedBody::html(
            "<i>".repeat(html_budget::MAX_DEPTH + 1),
        ));
        let mut msgtype = MessageType::Image(image);

        sanitize_msgtype(&mut msgtype, RemoveReplyFallback::No);

        let MessageType::Image(image) = msgtype else {
            panic!("an image");
        };
        assert!(image.formatted.is_none());
        assert_eq!(image.body, "a cat");
    }

    #[test]
    fn a_body_that_may_repeat_a_spoiler_of_html_over_budget_is_not_shown() {
        let too_deep = "<div>".repeat(html_budget::MAX_DEPTH + 1);
        let mut msgtype = MessageType::text_html(
            "the butler did it",
            format!("{too_deep}<span data-mx-spoiler>the butler did it</span>"),
        );

        sanitize_msgtype(&mut msgtype, RemoveReplyFallback::No);

        let MessageType::Text(text) = msgtype else {
            panic!("a text message");
        };
        assert!(text.formatted.is_none());
        assert_eq!(text.body, "[Spoiler]");
    }

    #[test]
    fn a_caption_that_may_repeat_a_spoiler_of_html_over_budget_is_not_shown() {
        let mut image = ruma::events::room::message::ImageMessageEventContent::plain(
            "the butler did it".to_owned(),
            ruma::owned_mxc_uri!("mxc://localhost/cat"),
        );
        image.filename = Some("cat.png".to_owned());
        image.formatted = Some(FormattedBody::html(format!(
            "<span data-mx-spoiler>the butler did it</span>{}",
            "<i>".repeat(html_budget::MAX_DEPTH + 1)
        )));
        let mut msgtype = MessageType::Image(image);

        sanitize_msgtype(&mut msgtype, RemoveReplyFallback::No);

        let MessageType::Image(image) = msgtype else {
            panic!("an image");
        };
        assert!(image.formatted.is_none());
        assert_eq!(image.caption(), Some("[Spoiler]"));
    }

    #[test]
    fn a_body_of_html_that_serializes_over_budget_with_a_spoiler_is_not_shown() {
        let raw = format!(
            "<span data-mx-spoiler>secret</span>{}",
            "&".repeat(html_budget::MAX_BYTES / 2)
        );

        assert_eq!(
            shown_body_and_html("secret", &raw, RemoveReplyFallback::No),
            ("[Spoiler]".to_owned(), None)
        );
    }

    #[test]
    fn html_that_is_over_budget_only_once_sanitized_is_not_shown() {
        let formats: String = (0..95)
            .map(|n| format!("<code class=\"language-l{n}\">"))
            .collect();
        let held_by_object = format!("<p>{formats}<object><div>{}", "<p>x".repeat(200));
        let raw = format!("<span data-mx-spoiler>secret</span>{held_by_object}");
        assert!(html_budget::parse(&raw).is_some());

        assert_eq!(sanitized_message_html(&raw, RemoveReplyFallback::No), None);
        assert_eq!(
            shown_body_and_html("secret", &raw, RemoveReplyFallback::No),
            ("[Spoiler]".to_owned(), None)
        );
        assert_eq!(
            shown_body_and_html("x", &held_by_object, RemoveReplyFallback::No),
            ("x".to_owned(), None)
        );
    }

    #[test]
    fn html_without_content_free_elements_sanitizes_like_the_plain_mode() {
        let raw = "<p>a &lt;script&gt; b</p><unknown>kept</unknown>";

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::No),
            Some(unwrapped(raw))
        );
    }
}
