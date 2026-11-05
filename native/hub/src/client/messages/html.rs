//! The HTML shown for a timeline message.
//!
//! The SDK sanitizes message HTML by unwrapping elements the Matrix spec does
//! not allow, which keeps their text: the source of a `<script>` or `<style>`
//! would show up as message text. The event's own HTML is sanitized again
//! here with such elements removed along with their content.

use matrix_sdk::ruma::html::{
    Html, HtmlSanitizerMode, RemoveReplyFallback, SanitizerConfig, sanitize_html,
};
use matrix_sdk_ui::timeline::EventTimelineItem;

/// Elements whose content is code or metadata rather than message text.
const CONTENT_FREE_ELEMENTS: [&str; 10] = [
    "script", "style", "textarea", "title", "iframe", "noscript", "noembed", "noframes", "xmp",
    "template",
];

/// Mirrors the mode the SDK's timeline sanitizes with.
const SDK_SANITIZER_MODE: HtmlSanitizerMode = HtmlSanitizerMode::Compat;

/// [sanitized] is the HTML the SDK shows for [event], minus the content of
/// elements that only hold code or metadata.
pub(in crate::client) fn displayed_formatted_body(
    event: &EventTimelineItem,
    sanitized: String,
) -> String {
    let is_edited = event
        .content()
        .as_message()
        .is_some_and(|message| message.is_edited());
    let raw = displayed_raw_formatted_body(
        is_edited,
        event.latest_edit_json().map(|json| json.json().get()),
        event.original_json().map(|json| json.json().get()),
    );
    raw.and_then(|raw| without_content_free_elements(&raw, &sanitized))
        .unwrap_or(sanitized)
}

/// The event HTML the SDK built the displayed message from. An edited message
/// only shows its latest edit; a local edit echo has no edit JSON yet, and its
/// original must not stand in for it.
fn displayed_raw_formatted_body(
    is_edited: bool,
    latest_edit_json: Option<&str>,
    original_json: Option<&str>,
) -> Option<String> {
    if is_edited {
        raw_formatted_body(latest_edit_json?, true)
    } else {
        raw_formatted_body(original_json?, false)
    }
}

/// [body] as HTML that shows the same text.
pub(in crate::client) fn plain_text_html(body: &str) -> String {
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
pub(in crate::client) fn is_plain_text_html(html: &str, body: &str) -> bool {
    html.replace("<br>", "<br/>").replace("&nbsp;", "\u{a0}") == plain_text_html(body)
}

fn raw_formatted_body(event_json: &str, is_edit: bool) -> Option<String> {
    let json: serde_json::Value = serde_json::from_str(event_json).ok()?;
    let mut content = json.get("content")?;
    if is_edit {
        content = content.get("m.new_content")?;
    }
    content.get("formatted_body")?.as_str().map(String::from)
}

/// Re-sanitizes [raw] without content-free elements, keeping the SDK's reply
/// fallback handling: whichever mode reproduces [sanitized] is the one it used.
fn without_content_free_elements(raw: &str, sanitized: &str) -> Option<String> {
    if !CONTENT_FREE_ELEMENTS
        .iter()
        .any(|name| contains_start_tag(raw, name))
    {
        return None;
    }
    let reply_fallback = [RemoveReplyFallback::No, RemoveReplyFallback::Yes]
        .into_iter()
        .find(|&reply_fallback| {
            sanitize_html(raw, SDK_SANITIZER_MODE, reply_fallback) == sanitized
        })?;
    Some(sanitized_message_html(raw, reply_fallback))
}

/// [raw] sanitized like the SDK's timeline does, but with content-free
/// elements removed along with their content.
pub(in crate::client) fn sanitized_message_html(
    raw: &str,
    reply_fallback: RemoveReplyFallback,
) -> String {
    let mut config =
        SanitizerConfig::with_mode(SDK_SANITIZER_MODE).remove_elements(CONTENT_FREE_ELEMENTS);
    if reply_fallback == RemoveReplyFallback::Yes {
        config = config.remove_reply_fallback();
    }
    let html = Html::parse(raw);
    html.sanitize_with(&config);
    html.to_string()
}

fn contains_start_tag(html: &str, name: &str) -> bool {
    html.match_indices('<').any(|(index, _)| {
        html.get(index + 1..index + 1 + name.len())
            .is_some_and(|candidate| candidate.eq_ignore_ascii_case(name))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sdk_sanitized(raw: &str, reply_fallback: RemoveReplyFallback) -> String {
        sanitize_html(raw, SDK_SANITIZER_MODE, reply_fallback)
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
        assert!(is_plain_text_html(
            &sdk_sanitized(&html, RemoveReplyFallback::No),
            body
        ));
    }

    #[test]
    fn html_with_formatting_is_more_than_plain_text() {
        assert!(!is_plain_text_html("<b>bold</b>", "bold"));
        assert!(!is_plain_text_html("&lt;b&gt;", "<b>x"));
    }

    #[test]
    fn script_and_style_are_dropped_with_their_content() {
        let raw = "<p>a<script>alert(1)</script><STYLE>p{color:red}</STYLE>b</p>";
        let sanitized = sdk_sanitized(raw, RemoveReplyFallback::No);
        assert!(sanitized.contains("alert(1)"));

        assert_eq!(
            without_content_free_elements(raw, &sanitized).as_deref(),
            Some("<p>ab</p>")
        );
    }

    #[test]
    fn a_removed_reply_fallback_stays_removed() {
        let raw = "<mx-reply><blockquote>quoted</blockquote></mx-reply>answer<script>x</script>";
        let sanitized = sdk_sanitized(raw, RemoveReplyFallback::Yes);

        assert_eq!(
            without_content_free_elements(raw, &sanitized).as_deref(),
            Some("answer")
        );
    }

    #[test]
    fn html_that_is_not_on_display_is_ignored() {
        let shown_edit = sdk_sanitized("<b>edited</b>", RemoveReplyFallback::No);

        assert_eq!(
            without_content_free_elements("original<script>x</script>", &shown_edit),
            None
        );
    }

    #[test]
    fn html_without_content_free_elements_is_left_to_the_sdk() {
        let raw = "<p>a &lt;script&gt; b</p><unknown>kept</unknown>";
        let sanitized = sdk_sanitized(raw, RemoveReplyFallback::No);

        assert_eq!(without_content_free_elements(raw, &sanitized), None);
    }

    #[test]
    fn edits_read_the_new_content() {
        let json =
            r#"{"content":{"formatted_body":"* old","m.new_content":{"formatted_body":"new"}}}"#;

        assert_eq!(raw_formatted_body(json, true).as_deref(), Some("new"));
        assert_eq!(raw_formatted_body(json, false).as_deref(), Some("* old"));
    }

    #[test]
    fn an_edited_message_never_falls_back_to_its_original() {
        let original = r#"{"content":{"formatted_body":"<p>a<script>x</script>b</p>"}}"#;
        let edit = r#"{"content":{"formatted_body":"* <p>axb</p>","m.new_content":{"formatted_body":"<p>axb</p>"}}}"#;
        let shown_edit = sdk_sanitized("<p>axb</p>", RemoveReplyFallback::No);
        assert_eq!(
            sdk_sanitized("<p>a<script>x</script>b</p>", RemoveReplyFallback::No),
            shown_edit
        );

        assert_eq!(
            without_content_free_elements("<p>a<script>x</script>b</p>", &shown_edit).as_deref(),
            Some("<p>ab</p>")
        );

        let raw = displayed_raw_formatted_body(true, Some(edit), Some(original));
        assert_eq!(raw.as_deref(), Some("<p>axb</p>"));
        assert_eq!(
            raw.and_then(|raw| without_content_free_elements(&raw, &shown_edit)),
            None
        );
    }

    #[test]
    fn a_local_edit_echo_keeps_the_sdk_html() {
        let original = r#"{"content":{"formatted_body":"<p>a<script>x</script>b</p>"}}"#;

        assert_eq!(
            displayed_raw_formatted_body(true, None, Some(original)),
            None
        );
    }

    #[test]
    fn an_unedited_message_reads_its_original() {
        let original = r#"{"content":{"formatted_body":"<p>a<script>x</script>b</p>"}}"#;

        assert_eq!(
            displayed_raw_formatted_body(false, None, Some(original)).as_deref(),
            Some("<p>a<script>x</script>b</p>")
        );
    }
}
