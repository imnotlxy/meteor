//! The HTML shown for a timeline message.
//!
//! Sanitizing unwraps elements the Matrix spec does not allow, which keeps
//! their text: the source of a `<script>` or `<style>` would show up as
//! message text, so such elements go along with their content.

use crate::html_budget;
use ruma::{
    events::room::message::{
        FormattedBody, MessageFormat, MessageType, sanitize::remove_plain_reply_fallback,
    },
    html::{HtmlSanitizerMode, RemoveReplyFallback, SanitizerConfig},
};

/// Elements whose content is code or metadata rather than message text.
const CONTENT_FREE_ELEMENTS: [&str; 10] = [
    "script", "style", "textarea", "title", "iframe", "noscript", "noembed", "noframes", "xmp",
    "template",
];

/// Keeps the deprecated tags and attributes old clients still send.
const SANITIZER_MODE: HtmlSanitizerMode = HtmlSanitizerMode::Compat;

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

/// [raw] as a message bubble shows it, or `None` when it is over the
/// [`html_budget`] and the plain body is shown instead.
pub fn sanitized_message_html(raw: &str, reply_fallback: RemoveReplyFallback) -> Option<String> {
    let mut config =
        SanitizerConfig::with_mode(SANITIZER_MODE).remove_elements(CONTENT_FREE_ELEMENTS);
    if reply_fallback == RemoveReplyFallback::Yes {
        config = config.remove_reply_fallback();
    }
    let html = html_budget::parse(raw)?;
    html.sanitize_with(&config);
    // Serializing closes what was left open and escapes, so the result can
    // be longer than what Dart may parse.
    Some(html.to_string()).filter(|html| html.len() <= html_budget::MAX_BYTES)
}

/// Makes `msgtype` what a bubble shows: its HTML sanitized, or gone when it
/// is over the [`html_budget`], and without the reply fallback of a message
/// that is a reply.
pub fn sanitize_msgtype(msgtype: &mut MessageType, reply_fallback: RemoveReplyFallback) {
    // The spec has reply fallbacks in the body of these alone.
    let (formatted, body_with_reply_fallback) = match msgtype {
        MessageType::Text(text) => (&mut text.formatted, Some(&mut text.body)),
        MessageType::Notice(notice) => (&mut notice.formatted, Some(&mut notice.body)),
        MessageType::Emote(emote) => (&mut emote.formatted, Some(&mut emote.body)),
        MessageType::Image(image) => (&mut image.formatted, None),
        MessageType::Video(video) => (&mut video.formatted, None),
        MessageType::Audio(audio) => (&mut audio.formatted, None),
        MessageType::File(file) => (&mut file.formatted, None),
        _ => return,
    };
    if let Some(html) = formatted
        .as_ref()
        .filter(|formatted| formatted.format == MessageFormat::Html)
    {
        *formatted = sanitized_message_html(&html.body, reply_fallback).map(FormattedBody::html);
    }
    if let Some(body) = body_with_reply_fallback
        && reply_fallback == RemoveReplyFallback::Yes
    {
        *body = remove_plain_reply_fallback(body).to_owned();
    }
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
    fn html_without_content_free_elements_sanitizes_like_the_plain_mode() {
        let raw = "<p>a &lt;script&gt; b</p><unknown>kept</unknown>";

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::No),
            Some(unwrapped(raw))
        );
    }
}
