//! Custom emoticons (MSC2545 `<img data-mx-emoticon>`) in text previews.
//!
//! The plain `body` of such a message only has the `:shortcode:`, so the
//! preview is rebuilt from the formatted body as runs of text and emoticons.

use crate::{html_budget, spoilers::spoiler_fallback};
use meteor_dto::PreviewTextSpanData;
use ruma::html::{ElementData, NodeData, NodeRef};

/// The runs of `html` with custom emoticons as images and every other markup
/// flattened to single-line text, or `None` when it has no emoticons or is
/// over the [`html_budget`].
pub fn emoticon_spans(html: &str) -> Option<Vec<PreviewTextSpanData>> {
    if !html.contains("<img") {
        return None;
    }
    let mut spans = SpanBuilder::default();
    for child in html_budget::parse(html)?.children() {
        spans.visit(&child);
    }
    spans.has_emoticon.then(|| spans.finish())
}

/// The plain text the runs spell out, emoticons written as their shortcode.
pub fn spans_plain_text(spans: &[PreviewTextSpanData]) -> String {
    spans
        .iter()
        .map(|span| match span {
            PreviewTextSpanData::Text { text } => text.as_str(),
            PreviewTextSpanData::Emoticon { shortcode, .. } => shortcode.as_str(),
        })
        .collect()
}

#[derive(Default)]
struct SpanBuilder {
    spans: Vec<PreviewTextSpanData>,
    has_emoticon: bool,
}

impl SpanBuilder {
    fn visit(&mut self, node: &NodeRef) {
        match node.data() {
            NodeData::Text(text) => self.push_text(&text.borrow()),
            NodeData::Element(element) => self.visit_element(node, element),
            NodeData::Document | NodeData::Other => self.visit_children(node),
        }
    }

    fn visit_children(&mut self, node: &NodeRef) {
        for child in node.children() {
            self.visit(&child);
        }
    }

    fn visit_element(&mut self, node: &NodeRef, element: &ElementData) {
        let name = element.name.local.as_ref().to_ascii_lowercase();
        match name.as_str() {
            "mx-reply" => {}
            "img" => self.push_image(element),
            "br" => self.push_text(" "),
            _ => {
                if let Some(reason) = attribute(element, "data-mx-spoiler") {
                    self.push_text(&spoiler_fallback(Some(&reason)));
                    return;
                }
                // Block elements would otherwise glue the words of adjacent
                // paragraphs or list items together.
                self.push_text(" ");
                self.visit_children(node);
                self.push_text(" ");
            }
        }
    }

    fn push_image(&mut self, element: &ElementData) {
        let alt = attribute(element, "alt")
            .or_else(|| attribute(element, "title"))
            .unwrap_or_default();
        let url = attribute(element, "src").filter(|src| src.starts_with("mxc://"));
        // ruma's HTML sanitizer drops `data-mx-emoticon` from timeline
        // items, so a `:shortcode:` alt also marks an emoticon, as in
        // `message_text.dart`.
        let is_emoticon = attribute(element, "data-mx-emoticon").is_some()
            || is_shortcode(&alt)
            || attribute(element, "title").is_some_and(|title| is_shortcode(&title));
        match url.filter(|_| is_emoticon) {
            Some(url) => {
                self.has_emoticon = true;
                self.spans.push(PreviewTextSpanData::Emoticon {
                    url,
                    shortcode: alt,
                });
            }
            None => self.push_text(&alt),
        }
    }

    fn push_text(&mut self, text: &str) {
        if let Some(PreviewTextSpanData::Text { text: last }) = self.spans.last_mut() {
            last.push_str(text);
        } else {
            self.spans.push(PreviewTextSpanData::Text {
                text: text.to_owned(),
            });
        }
    }

    /// Collapses whitespace across runs, as for plain-text previews.
    fn finish(self) -> Vec<PreviewTextSpanData> {
        let mut spans = Vec::with_capacity(self.spans.len());
        let mut pending_space = false;
        for span in self.spans {
            match span {
                PreviewTextSpanData::Text { text } => {
                    let mut collapsed = String::new();
                    for character in text.chars() {
                        if character.is_whitespace() {
                            pending_space = true;
                            continue;
                        }
                        if pending_space && (!collapsed.is_empty() || !spans.is_empty()) {
                            collapsed.push(' ');
                        }
                        pending_space = false;
                        collapsed.push(character);
                    }
                    if !collapsed.is_empty() {
                        spans.push(PreviewTextSpanData::Text { text: collapsed });
                    }
                }
                emoticon @ PreviewTextSpanData::Emoticon { .. } => {
                    if pending_space && !spans.is_empty() {
                        spans.push(PreviewTextSpanData::Text {
                            text: " ".to_owned(),
                        });
                    }
                    pending_space = false;
                    spans.push(emoticon);
                }
            }
        }
        merge_adjacent_text(spans)
    }
}

fn merge_adjacent_text(spans: Vec<PreviewTextSpanData>) -> Vec<PreviewTextSpanData> {
    let mut merged: Vec<PreviewTextSpanData> = Vec::with_capacity(spans.len());
    for span in spans {
        if let (
            Some(PreviewTextSpanData::Text { text: last }),
            PreviewTextSpanData::Text { text },
        ) = (merged.last_mut(), &span)
        {
            last.push_str(text);
            continue;
        }
        merged.push(span);
    }
    merged
}

fn attribute(element: &ElementData, name: &str) -> Option<String> {
    element
        .attrs
        .borrow()
        .iter()
        .find(|attribute| attribute.name.local.as_ref().eq_ignore_ascii_case(name))
        .map(|attribute| attribute.value.to_string())
}

fn is_shortcode(text: &str) -> bool {
    text.len() > 2
        && text.starts_with(':')
        && text.ends_with(':')
        && !text[1..text.len() - 1].contains([':', ' ', '\t', '\n'])
}

#[cfg(test)]
mod tests {
    use super::{emoticon_spans, spans_plain_text};
    use crate::html_budget;
    use meteor_dto::PreviewTextSpanData;

    fn text(text: &str) -> PreviewTextSpanData {
        PreviewTextSpanData::Text {
            text: text.to_owned(),
        }
    }

    fn emoticon(url: &str, shortcode: &str) -> PreviewTextSpanData {
        PreviewTextSpanData::Emoticon {
            url: url.to_owned(),
            shortcode: shortcode.to_owned(),
        }
    }

    #[test]
    fn splits_text_around_emoticons() {
        let spans = emoticon_spans(
            r#"Party <img data-mx-emoticon src="mxc://localhost/party" alt=":party:" title=":party:" height="32" /> time"#,
        );
        assert_eq!(
            spans,
            Some(vec![
                text("Party "),
                emoticon("mxc://localhost/party", ":party:"),
                text(" time"),
            ])
        );
        assert_eq!(
            spans.as_deref().map(spans_plain_text),
            Some("Party :party: time".to_owned())
        );
    }

    #[test]
    fn accepts_shortcode_alt_without_the_emoticon_attribute() {
        assert_eq!(
            emoticon_spans(
                r#"<img src="mxc://localhost/a" alt=":a:"><img src="mxc://localhost/b" alt=":b:">"#
            ),
            Some(vec![
                emoticon("mxc://localhost/a", ":a:"),
                emoticon("mxc://localhost/b", ":b:"),
            ])
        );
    }

    #[test]
    fn html_over_budget_has_no_spans() {
        let html = format!(
            r#"{}<img data-mx-emoticon src="mxc://localhost/a" alt=":a:">"#,
            "<div>".repeat(html_budget::MAX_DEPTH + 1)
        );

        assert_eq!(emoticon_spans(&html), None);
    }

    #[test]
    fn ignores_html_without_emoticons() {
        assert_eq!(emoticon_spans("<b>bold</b>"), None);
        assert_eq!(
            emoticon_spans(r#"<img src="mxc://localhost/cat" alt="a cat">"#),
            None
        );
        assert_eq!(
            emoticon_spans(r#"<img data-mx-emoticon src="https://example.org/a.png" alt=":a:">"#),
            None
        );
    }

    #[test]
    fn flattens_blocks_and_hides_replies_and_spoilers() {
        assert_eq!(
            emoticon_spans(concat!(
                "<mx-reply><blockquote>quoted</blockquote></mx-reply>",
                "<p>one</p><p>two <span data-mx-spoiler>secret</span>",
                r#"<img data-mx-emoticon src="mxc://localhost/a" alt=":a:"></p>"#,
            )),
            Some(vec![
                text("one two [Spoiler]"),
                emoticon("mxc://localhost/a", ":a:"),
            ])
        );
    }
}
