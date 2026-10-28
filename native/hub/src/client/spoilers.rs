//! Text spoilers (`<span data-mx-spoiler>`) and MSC4193 media spoilers.
//!
//! Anything shown outside a rendered message bubble (room list previews,
//! notifications, reply previews, search) only has plain text and cannot hide
//! a spoiler, so it goes through [`spoiler_safe_body`]. Media spoilers are not
//! modelled by ruma, so their flags are read from the raw event JSON.

use matrix_sdk::ruma::html::{Html, NodeData, NodeRef};
use serde_json::Value;
use std::{
    collections::HashMap,
    sync::{LazyLock, Mutex},
};

/// Unstable MSC4193 keys, flat in the media event content.
pub(super) const MSC4193_SPOILER_KEY: &str = "page.codeberg.everypizza.msc4193.spoiler";
pub(super) const MSC4193_SPOILER_REASON_KEY: &str =
    "page.codeberg.everypizza.msc4193.spoiler.reason";
/// Stable MSC4193 form: `"m.spoiler": { "reason": "…" }`.
const STABLE_SPOILER_KEY: &str = "m.spoiler";

#[derive(Clone, Debug, Default, PartialEq)]
pub struct MediaSpoiler {
    pub reason: Option<String>,
}

/// A local echo has no event JSON to read the spoiler keys from, so spoiler
/// media sent from this client is remembered by its upload URI until the
/// remote echo replaces it.
static PENDING_MEDIA_SPOILERS: LazyLock<Mutex<HashMap<String, MediaSpoiler>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

pub(super) fn remember_pending_media_spoiler(media_uri: String, spoiler: MediaSpoiler) {
    if let Ok(mut pending) = PENDING_MEDIA_SPOILERS.lock() {
        pending.insert(media_uri, spoiler);
    }
}

pub(super) fn pending_media_spoiler(media_uri: &str) -> Option<MediaSpoiler> {
    PENDING_MEDIA_SPOILERS
        .lock()
        .ok()
        .and_then(|pending| pending.get(media_uri).cloned())
}

pub(super) fn forget_pending_media_spoiler(media_uri: &str) {
    if let Ok(mut pending) = PENDING_MEDIA_SPOILERS.lock() {
        pending.remove(media_uri);
    }
}

pub(super) fn media_spoiler_from_event_json(event_json: &str) -> Option<MediaSpoiler> {
    let event: Value = serde_json::from_str(event_json).ok()?;
    media_spoiler_from_content(event.get("content")?)
}

pub(super) fn media_spoiler_from_content(content: &Value) -> Option<MediaSpoiler> {
    if content.get(MSC4193_SPOILER_KEY).and_then(Value::as_bool) == Some(true) {
        return Some(MediaSpoiler {
            reason: non_empty_reason(content.get(MSC4193_SPOILER_REASON_KEY)),
        });
    }
    let stable = content.get(STABLE_SPOILER_KEY)?;
    if !stable.is_object() {
        return None;
    }
    Some(MediaSpoiler {
        reason: non_empty_reason(stable.get("reason")),
    })
}

fn non_empty_reason(value: Option<&Value>) -> Option<String> {
    let reason = value?.as_str()?.trim();
    (!reason.is_empty()).then(|| reason.to_owned())
}

/// `[Spoiler]` / `[Spoiler for reason]`, the fallback the spec shows for
/// `body` (without the optional uploaded-text link).
pub(super) fn spoiler_fallback(reason: Option<&str>) -> String {
    match reason.map(str::trim).filter(|reason| !reason.is_empty()) {
        Some(reason) => format!("[Spoiler for {reason}]"),
        None => "[Spoiler]".to_owned(),
    }
}

/// Returns `body` unless it repeats text that `formatted_html` hides in a
/// spoiler; such non-compliant bodies are rebuilt from the HTML with every
/// spoiler replaced by its fallback.
pub(super) fn spoiler_safe_body(body: &str, formatted_html: Option<&str>) -> String {
    let Some(html) = formatted_html.filter(|html| html.contains("data-mx-spoiler")) else {
        return body.to_owned();
    };
    let mut text = SpoilerSafeText::default();
    let document = Html::parse(html);
    for child in document.children() {
        text.visit(&child);
    }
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
    fn pending_spoilers_round_trip() {
        let uri = "mxc://localhost/pending-test";
        remember_pending_media_spoiler(uri.to_owned(), MediaSpoiler::default());
        assert_eq!(pending_media_spoiler(uri), Some(MediaSpoiler::default()));
        forget_pending_media_spoiler(uri);
        assert_eq!(pending_media_spoiler(uri), None);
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
