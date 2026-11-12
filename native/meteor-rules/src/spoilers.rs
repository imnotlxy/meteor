//! Text spoilers (`<span data-mx-spoiler>`) and MSC4193 media spoilers.
//!
//! Anything shown outside a rendered message bubble (room list previews,
//! notifications, reply previews, search) only has plain text and cannot hide
//! a spoiler, so it goes through [`spoiler_safe_body`], or previews read the
//! HTML's text through [`formatted_plain_text`]. Media spoilers are not
//! modelled by ruma, so their flags are read from the raw event JSON.

use crate::{html_budget, text::trimmed_non_empty};
use ruma::{
    html::{NodeData, NodeRef},
    serde::Raw,
};
use serde_json::Value;

/// Unstable MSC4193 keys, flat in the media event content.
pub const MSC4193_SPOILER_KEY: &str = "page.codeberg.everypizza.msc4193.spoiler";
pub const MSC4193_SPOILER_REASON_KEY: &str = "page.codeberg.everypizza.msc4193.spoiler.reason";
/// Stable MSC4193 form: `"m.spoiler": { "reason": "…" }`.
const STABLE_SPOILER_KEY: &str = "m.spoiler";

#[derive(Clone, Debug, Default, PartialEq)]
pub struct MediaSpoiler {
    pub reason: Option<String>,
}

/// The upload URI in a media event's content, encrypted or not.
pub fn media_uri_of_content<T>(content: &Raw<T>) -> Option<String> {
    let content: Value = serde_json::from_str(content.json().get()).ok()?;
    let uri = content
        .get("url")
        .or_else(|| content.get("file")?.get("url"))?;
    uri.as_str().map(str::to_owned)
}

pub fn media_spoiler_from_event_json(event_json: &str) -> Option<MediaSpoiler> {
    let event: Value = serde_json::from_str(event_json).ok()?;
    media_spoiler_from_content(event.get("content")?)
}

pub fn media_spoiler_from_content(content: &Value) -> Option<MediaSpoiler> {
    if content.get(MSC4193_SPOILER_KEY).and_then(Value::as_bool) == Some(true) {
        return Some(MediaSpoiler {
            reason: trimmed_non_empty(
                content
                    .get(MSC4193_SPOILER_REASON_KEY)
                    .and_then(Value::as_str),
            ),
        });
    }
    let stable = content.get(STABLE_SPOILER_KEY)?;
    if !stable.is_object() {
        return None;
    }
    Some(MediaSpoiler {
        reason: trimmed_non_empty(stable.get("reason").and_then(Value::as_str)),
    })
}

/// `[Spoiler]` / `[Spoiler for reason]`, the fallback the spec shows for
/// `body` (without the optional uploaded-text link).
pub fn spoiler_fallback(reason: Option<&str>) -> String {
    match reason.map(str::trim).filter(|reason| !reason.is_empty()) {
        Some(reason) => format!("[Spoiler for {reason}]"),
        None => "[Spoiler]".to_owned(),
    }
}

/// The text `formatted_html` shows, without its reply fallback and with every
/// spoiler replaced by its fallback. Previews prefer it to `body`, which
/// clients fill with the Markdown source the HTML was rendered from. `None`
/// for HTML over the [`html_budget`], which is not shown anywhere.
pub fn formatted_plain_text(formatted_html: &str) -> Option<String> {
    Some(
        SpoilerSafeText::of_html(formatted_html)?
            .output
            .trim()
            .to_owned(),
    )
}

/// Whether `html` may hide text in a spoiler. It looks for the name of the
/// attribute in any case, as the parser lowers names, and nowhere in
/// particular, so it holds for HTML over the [`html_budget`] too.
pub fn may_hide_spoiler(html: &str) -> bool {
    const ATTRIBUTE: &[u8] = b"data-mx-spoiler";
    html.as_bytes()
        .windows(ATTRIBUTE.len())
        .any(|name| name.eq_ignore_ascii_case(ATTRIBUTE))
}

/// Returns `body` unless it repeats text that `formatted_html` hides in a
/// spoiler; such non-compliant bodies are rebuilt from the HTML with every
/// spoiler replaced by its fallback. Which text HTML over the
/// [`html_budget`] hides is not known, so a body that may repeat it becomes
/// the fallback as a whole.
pub fn spoiler_safe_body(body: &str, formatted_html: Option<&str>) -> String {
    let Some(html) = formatted_html.filter(|html| may_hide_spoiler(html)) else {
        return body.to_owned();
    };
    let Some(text) = SpoilerSafeText::of_html(html) else {
        return spoiler_fallback(None);
    };
    let leaks_spoiler = text
        .spoiled_texts
        .iter()
        .map(|spoiled| spoiled.trim())
        .any(|spoiled| !spoiled.is_empty() && body.contains(spoiled));
    if !leaks_spoiler {
        return body.to_owned();
    }
    text.output.trim().to_owned()
}

#[derive(Default)]
struct SpoilerSafeText {
    output: String,
    spoiled_texts: Vec<String>,
}

impl SpoilerSafeText {
    fn of_html(html: &str) -> Option<Self> {
        let mut text = Self::default();
        for child in html_budget::parse(html)?.children() {
            text.visit(&child);
        }
        Some(text)
    }

    fn visit(&mut self, node: &NodeRef) {
        match node.data() {
            NodeData::Text(text) => self.output.push_str(&text.borrow()),
            NodeData::Element(element) => {
                let name = element.name.local.as_ref().to_ascii_lowercase();
                if name == "mx-reply" {
                    return;
                }
                let spoiler_reason = element
                    .attrs
                    .borrow()
                    .iter()
                    .find(|attribute| attribute.name.local.as_ref() == "data-mx-spoiler")
                    .map(|attribute| attribute.value.to_string());
                if let Some(reason) = spoiler_reason {
                    let mut spoiled = SpoilerSafeText::default();
                    for child in node.children() {
                        spoiled.visit(&child);
                    }
                    self.spoiled_texts.push(spoiled.output);
                    self.spoiled_texts.extend(spoiled.spoiled_texts);
                    self.output.push_str(&spoiler_fallback(Some(&reason)));
                    return;
                }
                let is_block = matches!(
                    name.as_str(),
                    "p" | "div"
                        | "blockquote"
                        | "pre"
                        | "li"
                        | "ul"
                        | "ol"
                        | "tr"
                        | "h1"
                        | "h2"
                        | "h3"
                        | "h4"
                        | "h5"
                        | "h6"
                );
                if name == "br" || is_block {
                    self.break_line();
                }
                for child in node.children() {
                    self.visit(&child);
                }
                if is_block {
                    self.break_line();
                }
            }
            NodeData::Document | NodeData::Other => {
                for child in node.children() {
                    self.visit(&child);
                }
            }
        }
    }

    fn break_line(&mut self) {
        if !self.output.is_empty() && !self.output.ends_with('\n') {
            self.output.push('\n');
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_unstable_msc4193_keys() {
        let content = json!({
            "msgtype": "m.image",
            MSC4193_SPOILER_KEY: true,
            MSC4193_SPOILER_REASON_KEY: "ending of the book",
        });
        assert_eq!(
            media_spoiler_from_content(&content),
            Some(MediaSpoiler {
                reason: Some("ending of the book".to_owned())
            })
        );
    }

    #[test]
    fn unstable_flag_without_reason() {
        let content = json!({ MSC4193_SPOILER_KEY: true, MSC4193_SPOILER_REASON_KEY: " " });
        assert_eq!(
            media_spoiler_from_content(&content),
            Some(MediaSpoiler::default())
        );
    }

    #[test]
    fn reads_stable_msc4193_key() {
        let content = json!({ "m.spoiler": { "reason": "gore" } });
        assert_eq!(
            media_spoiler_from_content(&content),
            Some(MediaSpoiler {
                reason: Some("gore".to_owned())
            })
        );
        assert_eq!(
            media_spoiler_from_content(&json!({ "m.spoiler": {} })),
            Some(MediaSpoiler::default())
        );
    }

    #[test]
    fn ignores_missing_or_false_flag() {
        assert_eq!(
            media_spoiler_from_content(&json!({ "msgtype": "m.image" })),
            None
        );
        assert_eq!(
            media_spoiler_from_content(&json!({ MSC4193_SPOILER_KEY: false })),
            None
        );
    }

    #[test]
    fn reads_flag_from_event_json() {
        let event = json!({
            "type": "m.room.message",
            "content": { "msgtype": "m.image", MSC4193_SPOILER_KEY: true },
        });
        assert_eq!(
            media_spoiler_from_event_json(&event.to_string()),
            Some(MediaSpoiler::default())
        );
    }

    #[test]
    fn media_uris_are_read_from_plain_and_encrypted_content() {
        let plain = Raw::<Value>::from_json_string(
            json!({ "msgtype": "m.image", "url": "mxc://localhost/plain" }).to_string(),
        )
        .unwrap_or_else(|error| panic!("{error}"));
        let encrypted = Raw::<Value>::from_json_string(
            json!({ "msgtype": "m.image", "file": { "url": "mxc://localhost/encrypted" } })
                .to_string(),
        )
        .unwrap_or_else(|error| panic!("{error}"));
        assert_eq!(
            media_uri_of_content(&plain).as_deref(),
            Some("mxc://localhost/plain")
        );
        assert_eq!(
            media_uri_of_content(&encrypted).as_deref(),
            Some("mxc://localhost/encrypted")
        );
    }

    #[test]
    fn keeps_compliant_body() {
        let body = "Alice [Spoiler for health] in the movie.";
        let html = "Alice <span data-mx-spoiler=\"health\">lived</span> in the movie.";
        assert_eq!(spoiler_safe_body(body, Some(html)), body);
    }

    #[test]
    fn rebuilds_body_that_leaks_spoiler() {
        let body = "Alice lived happily in the movie.";
        let html = "Alice <span data-mx-spoiler>lived <b>happily</b></span> in the movie.";
        assert_eq!(
            spoiler_safe_body(body, Some(html)),
            "Alice [Spoiler] in the movie."
        );
    }

    #[test]
    fn rebuilds_with_reason_and_multiple_spoilers() {
        let body = "a b c";
        let html = "<p><span data-mx-spoiler='x'>a</span> b <span data-mx-spoiler>c</span></p>";
        assert_eq!(
            spoiler_safe_body(body, Some(html)),
            "[Spoiler for x] b [Spoiler]"
        );
    }

    #[test]
    fn html_over_budget_has_no_text_and_hides_a_body_it_may_spoil() {
        let too_deep = "<div>".repeat(html_budget::MAX_DEPTH + 1);
        let html = format!("{too_deep}<span data-mx-spoiler>secret</span>");

        assert_eq!(formatted_plain_text(&html), None);
        assert_eq!(spoiler_safe_body("secret", Some(&html)), "[Spoiler]");
        assert_eq!(spoiler_safe_body("plain", Some(&too_deep)), "plain");
    }

    #[test]
    fn a_spoiler_is_found_whatever_the_case_of_its_attribute() {
        assert!(may_hide_spoiler("<span DATA-MX-Spoiler>secret</span>"));
        assert!(!may_hide_spoiler("<span data-mx-color>plain</span>"));
        assert_eq!(
            spoiler_safe_body("secret", Some("<span DATA-MX-SPOILER>secret</span>")),
            "[Spoiler]"
        );
    }

    #[test]
    fn ignores_html_without_spoilers() {
        assert_eq!(spoiler_safe_body("plain", Some("<b>plain</b>")), "plain");
        assert_eq!(spoiler_safe_body("plain", None), "plain");
    }

    #[test]
    fn drops_reply_fallback() {
        let html = "<mx-reply><blockquote>quoted</blockquote></mx-reply>\
                    <span data-mx-spoiler>secret</span>";
        assert_eq!(spoiler_safe_body("secret", Some(html)), "[Spoiler]");
    }

    #[test]
    fn spoiler_fallback_text() {
        assert_eq!(spoiler_fallback(None), "[Spoiler]");
        assert_eq!(spoiler_fallback(Some("")), "[Spoiler]");
        assert_eq!(spoiler_fallback(Some("book")), "[Spoiler for book]");
    }
}
