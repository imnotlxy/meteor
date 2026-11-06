//! The HTML shown for a timeline message.
//!
//! Sanitizing unwraps elements the Matrix spec does not allow, which keeps
//! their text: the source of a `<script>` or `<style>` would show up as
//! message text, so such elements go along with their content.

use ruma::{
    events::room::message::{MessageFormat, MessageType},
    html::{Html, HtmlSanitizerMode, RemoveReplyFallback, SanitizerConfig},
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

/// [raw] as a message bubble shows it.
pub fn sanitized_message_html(raw: &str, reply_fallback: RemoveReplyFallback) -> String {
    let mut config =
        SanitizerConfig::with_mode(SANITIZER_MODE).remove_elements(CONTENT_FREE_ELEMENTS);
    if reply_fallback == RemoveReplyFallback::Yes {
        config = config.remove_reply_fallback();
    }
    let html = Html::parse(raw);
    html.sanitize_with(&config);
    html.to_string()
}

/// Makes `msgtype` what a bubble shows: its HTML sanitized, and without the
/// reply fallback of a message that is a reply.
pub fn sanitize_msgtype(msgtype: &mut MessageType, reply_fallback: RemoveReplyFallback) {
    let formatted = match msgtype {
        MessageType::Text(text) => text.formatted.as_mut(),
        MessageType::Notice(notice) => notice.formatted.as_mut(),
        MessageType::Emote(emote) => emote.formatted.as_mut(),
        MessageType::Image(image) => image.formatted.as_mut(),
        MessageType::Video(video) => video.formatted.as_mut(),
        MessageType::Audio(audio) => audio.formatted.as_mut(),
        MessageType::File(file) => file.formatted.as_mut(),
        _ => None,
    };
    if let Some(formatted) = formatted.filter(|formatted| formatted.format == MessageFormat::Html) {
        formatted.body = sanitized_message_html(&formatted.body, reply_fallback);
    }
    msgtype.sanitize(SANITIZER_MODE, reply_fallback);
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
            sanitized_message_html(raw, RemoveReplyFallback::No),
            "<p>ab</p>"
        );
    }

    #[test]
    fn a_removed_reply_fallback_stays_removed() {
        let raw = "<mx-reply><blockquote>quoted</blockquote></mx-reply>answer<script>x</script>";

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::Yes),
            "answer"
        );
    }

    #[test]
    fn html_without_content_free_elements_sanitizes_like_the_plain_mode() {
        let raw = "<p>a &lt;script&gt; b</p><unknown>kept</unknown>";

        assert_eq!(
            sanitized_message_html(raw, RemoveReplyFallback::No),
            unwrapped(raw)
        );
    }
}
