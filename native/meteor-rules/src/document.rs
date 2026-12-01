//! The document of a message's HTML: its text with what applies to which
//! part of it, split into the blocks that need a widget of their own. Dart
//! lays it out and never reads the HTML.
//!
//! Offsets count UTF-16 code units, as Dart's strings do, so the text is
//! built in them.
//!
//! A room member chooses the HTML, so the document grows no faster than the
//! HTML it is read from, and neither does what building it takes. Its text
//! is the text of the HTML and what an element adds to it: line breaks, the
//! marker and indentation of a list item, the reason of a spoiler. A run is
//! three numbers for one text node. Everything else a run has is in the
//! tables of the document, each distinct entry once: the parser copies an
//! `<a>` or a `<code>` left open into every paragraph after it, so a string
//! that is in the HTML once can be in the tree thousands of times.

use crate::html_budget;
use meteor_dto::{
    MessageAnchorData, MessageBlockData, MessageCellAlignment, MessageCodeBlockData,
    MessageDetailsData, MessageDocumentData, MessageEmoteDocumentData, MessageHtmlContentsData,
    MessageHtmlElementData, MessageHtmlImageData, MessageHtmlNodeData, MessageInlineImageData,
    MessageMarkupData, MessageRangeData, MessageRunData, MessageScriptData, MessageSpoilerData,
    MessageStyleData, MessageTableCellData, MessageTableData,
};
use ruma::html::{ElementData, Html, NodeData, NodeRef};
use std::{cell::RefCell, collections::HashMap, hash::Hash, rc::Rc};

/// Stands in the text for an inline image, which Dart draws in its place.
const IMAGE_PLACEHOLDER: u16 = 0xFFFC;
const NEWLINE: u16 = 0x0A;
const LANGUAGE_CLASS: &str = "language-";
const UNORDERED_LIST_MARKERS: [&str; 3] = ["•", "◦", "▪"];

/// Elements dropped together with everything in them: `mx-reply` holds a
/// reply fallback, which the reply preview already shows, and the others
/// hold code or metadata rather than message content.
const DROPPED_ELEMENTS: [&str; 11] = [
    "mx-reply", "template", "script", "style", "textarea", "title", "iframe", "noscript",
    "noembed", "noframes", "xmp",
];

/// Stands where Dart writes the sender of an emote. Any character that is
/// no white space would do, as only its place is read.
const SENDER_PLACEHOLDER: char = '\u{FFFC}';

/// The document of `html`, which is HTML as it is shown, or `None` when it
/// is over the [`html_budget`].
pub fn document_of_shown_html(html: &str) -> Option<MessageDocumentData> {
    html_budget::parse(html).map(|html| message_document(&html))
}

/// The document of the emote whose HTML is shown as `html`, with room for
/// its sender, or `None` when that is over the [`html_budget`].
///
/// The sender joins the first paragraph rather than standing apart from it.
/// Where it goes is decided on the HTML and not on its tree, so that the
/// document is the one of HTML with the sender written into it: text in
/// front can turn a lone quote into a block of its own, or keep the space
/// that would have been dropped at the start of a line.
pub fn emote_document_of_shown_html(html: &str) -> Option<MessageEmoteDocumentData> {
    let at = end_of_opening_paragraph(html).unwrap_or(0);
    let mut with_sender = String::with_capacity(html.len() + SENDER_PLACEHOLDER.len_utf8());
    with_sender.push_str(&html[..at]);
    with_sender.push(SENDER_PLACEHOLDER);
    with_sender.push_str(&html[at..]);
    let tree = html_budget::parse(&with_sender)?;
    let sender = sender_text_of(&tree)?;
    let joins_text = sender.len() > SENDER_PLACEHOLDER.len_utf8();
    let document = message_document(&tree);
    let starts_with_sender = matches!(
        document.blocks.first(),
        Some(MessageBlockData::Text(markup)) if markup.text.starts_with(SENDER_PLACEHOLDER)
    );
    starts_with_sender.then_some(MessageEmoteDocumentData {
        document,
        joins_text,
    })
}

/// Where the `<p>` that `html` starts with ends, if it starts with one:
/// what `^\s*<p(\s[^>]*)?>` matches in Dart, which names the same place for
/// the text it shows where there is no document.
fn end_of_opening_paragraph(html: &str) -> Option<usize> {
    let tag = html
        .trim_start_matches(is_regexp_space)
        .strip_prefix("<p")?;
    let attributes_end = match tag.chars().next()? {
        '>' => 0,
        c if is_regexp_space(c) => tag.find('>')?,
        _ => return None,
    };
    Some(html.len() - tag.len() + attributes_end + 1)
}

/// The text node the sender's placeholder is in: the first of the message,
/// or of the paragraph the message starts with.
fn sender_text_of(tree: &Html) -> Option<String> {
    let first = tree.children().find(|node| match node.data() {
        NodeData::Text(text) => !text.borrow().chars().all(is_html_space),
        _ => true,
    })?;
    let node = match first.as_element() {
        Some(element) if &*element.name.local == "p" => first.children().next()?,
        Some(_) => return None,
        None => first,
    };
    let NodeData::Text(text) = node.data() else {
        return None;
    };
    let text = text.borrow();
    text.starts_with(SENDER_PLACEHOLDER)
        .then(|| text.to_string())
}

/// The elements and text of `html` and the images it shows, or `None` when
/// it is over the [`html_budget`].
///
/// `html` need not be sanitized: nothing of what this returns is shown as
/// HTML. Dart turns it into the text its composer edits, and gives up on
/// the first element the composer could not have written.
pub fn contents_of_html(html: &str) -> Option<MessageHtmlContentsData> {
    let html = html_budget::parse(html)?;
    let mut images = Vec::new();
    collect_images(html.children(), &mut images);
    Some(MessageHtmlContentsData {
        nodes: nodes_of(html.children()),
        images,
    })
}

/// The images of these nodes that a document shows in its text: every one
/// outside the elements a document leaves out. A document also leaves out
/// what a table holds outside its cells, which the composer may as well
/// know.
fn collect_images(nodes: impl Iterator<Item = NodeRef>, images: &mut Vec<MessageHtmlImageData>) {
    for node in nodes {
        let Some(element) = node.as_element() else {
            continue;
        };
        let name = &*element.name.local;
        if DROPPED_ELEMENTS.contains(&name) {
            continue;
        }
        if name == "img"
            && let ImageSource::Shown { url, is_emoticon } = image_source_of(element)
        {
            images.push(MessageHtmlImageData {
                url,
                alt: image_alt_of(element),
                is_emoticon,
            });
        }
        collect_images(node.children(), images);
    }
}

fn nodes_of(nodes: impl Iterator<Item = NodeRef>) -> Vec<MessageHtmlNodeData> {
    nodes
        .filter_map(|node| match node.data() {
            NodeData::Text(text) => Some(MessageHtmlNodeData::Text(text.borrow().to_string())),
            NodeData::Element(element) => {
                Some(MessageHtmlNodeData::Element(MessageHtmlElementData {
                    name: element.name.local.to_string(),
                    attributes: element
                        .attrs
                        .borrow()
                        .iter()
                        .filter(|attribute| attribute.name.ns.is_empty())
                        .map(|attribute| {
                            (
                                attribute.name.local.to_string(),
                                attribute.value.to_string(),
                            )
                        })
                        .collect(),
                    children: nodes_of(node.children()),
                }))
            }
            _ => None,
        })
        .collect()
}

/// The document of a tree within the [`html_budget`], which bounds how deep
/// this recurses.
pub fn message_document(html: &Html) -> MessageDocumentData {
    let context = Context::default();
    let whole = markup_of(&context, html.children(), &Style::default());
    if needs_blocks(html.children(), false) || has_text_beside_quotes(&whole) {
        // The tables of the paragraph are not the ones of the blocks, which
        // number their spoilers anew.
        let in_blocks = Context::default();
        let blocks = blocks_of(&in_blocks, html.children(), &Style::default());
        if blocks
            .iter()
            .any(|block| !matches!(block, MessageBlockData::Text(_)))
        {
            return in_blocks.into_document(blocks);
        }
    }
    context.into_document(vec![MessageBlockData::Text(whole.markup)])
}

/// Values that are in a document once, in the order they were first met.
struct Table<T> {
    values: Vec<T>,
    indexes: HashMap<T, u32>,
}

impl<T> Default for Table<T> {
    fn default() -> Self {
        Self {
            values: Vec::new(),
            indexes: HashMap::new(),
        }
    }
}

impl<T: Clone + Eq + Hash> Table<T> {
    fn index_of(&mut self, value: T) -> u32 {
        if let Some(index) = self.indexes.get(&value) {
            return *index;
        }
        let index = offset(self.values.len());
        self.values.push(value.clone());
        self.indexes.insert(value, index);
        index
    }
}

/// What the builders of one document share.
#[derive(Default)]
struct Context {
    styles: RefCell<Table<MessageStyleData>>,
    anchors: RefCell<Table<MessageAnchorData>>,
    strings: RefCell<Table<String>>,
    /// How often each `<details>` content was seen so far, which tells
    /// identical ones in a message apart.
    details_occurrences: RefCell<HashMap<u64, u32>>,
    /// The `<summary>` elements shown as the summary of their `<details>`,
    /// which its body leaves out.
    shown_summaries: RefCell<Vec<*const NodeData>>,
}

impl Context {
    fn into_document(self, blocks: Vec<MessageBlockData>) -> MessageDocumentData {
        MessageDocumentData {
            blocks,
            styles: self.styles.into_inner().values,
            anchors: self.anchors.into_inner().values,
            strings: self.strings.into_inner().values,
        }
    }

    fn string(&self, value: String) -> u32 {
        self.strings.borrow_mut().index_of(value)
    }

    fn is_shown_summary(&self, node: &NodeRef) -> bool {
        self.shown_summaries
            .borrow()
            .contains(&std::ptr::from_ref(node.data()))
    }
}

#[derive(Clone, Default)]
struct Style {
    bold: bool,
    italic: bool,
    underline: bool,
    strike: bool,
    code: bool,
    quote: bool,
    preserve_whitespace: bool,
    /// The innermost `<a>` around the text, in the document's anchors.
    anchor: Option<u32>,
    heading_level: Option<u8>,
    /// Identifies the `data-mx-spoiler` span the text is in.
    spoiler: Option<Rc<()>>,
    spoiler_label: bool,
    color: Option<u32>,
    background_color: Option<u32>,
    script: Option<u32>,
    superscript: bool,
}

impl Style {
    fn has_formatting(&self) -> bool {
        self.bold
            || self.italic
            || self.underline
            || self.strike
            || self.code
            || self.anchor.is_some()
            || self.quote
            || self.heading_level.is_some()
            || self.spoiler.is_some()
            || self.spoiler_label
            || self.color.is_some()
            || self.background_color.is_some()
            || self.script.is_some()
    }
}

struct ListContext {
    ordered: bool,
    next_index: i64,
}

/// A run as it is built, with what the ranges of its block are read from.
struct Run {
    start: u32,
    end: u32,
    style: u32,
    spoiler: Option<u32>,
    script: Option<u32>,
    superscript: bool,
}

/// A markup with its text as Dart counts it.
struct Taken {
    units: Vec<u16>,
    markup: MessageMarkupData,
}

/// Turns nodes into markup. With `blocks`, tables, `<details>` and
/// `<blockquote>` end the text before them and become blocks of their own.
struct Builder<'a> {
    context: &'a Context,
    blocks: Option<Vec<MessageBlockData>>,
    style: Style,
    lists: Vec<ListContext>,
    script_count: u32,
    /// Counts the texts taken, which tells whether an element started in the
    /// text taken last.
    segment: u32,
    buffer: Vec<u16>,
    trailing_newlines: usize,
    runs: Vec<Run>,
    quotes: Vec<MessageRangeData>,
    code_blocks: Vec<MessageCodeBlockData>,
    images: Vec<MessageInlineImageData>,
    rules: Vec<u32>,
    spoiler_reasons: Vec<String>,
    spoiler_indexes: Vec<(Rc<()>, u32)>,
    /// The buffer length right after the empty line of the last `<hr>`,
    /// which already separates it from the next block.
    rule_end: Option<usize>,
}

fn markup_of(context: &Context, nodes: impl Iterator<Item = NodeRef>, style: &Style) -> Taken {
    let mut builder = Builder::new(context, style.clone(), None);
    builder.visit_all(nodes);
    builder.take_markup()
}

fn blocks_of(
    context: &Context,
    nodes: impl Iterator<Item = NodeRef>,
    style: &Style,
) -> Vec<MessageBlockData> {
    let mut builder = Builder::new(context, style.clone(), Some(Vec::new()));
    builder.visit_all(nodes);
    builder.end_text_block();
    builder.blocks.unwrap_or_default()
}

fn add_text_block(blocks: &mut Vec<MessageBlockData>, taken: Taken) {
    if !dart_trim_units(&taken.units).is_empty() || !taken.markup.rules.is_empty() {
        blocks.push(MessageBlockData::Text(taken.markup));
    }
}

impl<'a> Builder<'a> {
    fn new(context: &'a Context, style: Style, blocks: Option<Vec<MessageBlockData>>) -> Self {
        let mut builder = Self {
            context,
            blocks,
            style,
            lists: Vec::new(),
            script_count: 0,
            segment: 0,
            buffer: Vec::new(),
            trailing_newlines: 0,
            runs: Vec::new(),
            quotes: Vec::new(),
            code_blocks: Vec::new(),
            images: Vec::new(),
            rules: Vec::new(),
            spoiler_reasons: Vec::new(),
            spoiler_indexes: Vec::new(),
            rule_end: None,
        };
        builder.current_spoiler_index();
        builder
    }

    fn visit_all(&mut self, nodes: impl Iterator<Item = NodeRef>) {
        for node in nodes {
            match node.data() {
                NodeData::Text(text) => self.append_text(&text.borrow()),
                NodeData::Element(element) => {
                    let name = &*element.name.local;
                    if !DROPPED_ELEMENTS.contains(&name) && !self.context.is_shown_summary(&node) {
                        self.visit_element(&node, element, name);
                    }
                }
                _ => {}
            }
        }
    }

    fn visit_element(&mut self, node: &NodeRef, element: &ElementData, name: &str) {
        if self.blocks.is_some() && matches!(name, "table" | "details" | "blockquote") {
            self.visit_block(node, name);
            return;
        }
        match name {
            "br" => self.append_newline(),
            "img" => self.append_inline_image(element),
            "hr" => self.append_horizontal_rule(),
            "p" | "div" => {
                self.append_block_break();
                self.visit_children(node, self.style.clone());
                self.append_block_break();
            }
            "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => {
                self.append_block_break();
                let style = Style {
                    bold: true,
                    heading_level: name[1..].parse().ok(),
                    ..self.style.clone()
                };
                self.visit_children(node, style);
                self.append_block_break();
            }
            "blockquote" => {
                let style = Style {
                    quote: true,
                    ..self.style.clone()
                };
                if let Some(range) = self.visit_range(node, style) {
                    self.quotes.push(range);
                }
            }
            "pre" => {
                let style = Style {
                    code: true,
                    preserve_whitespace: true,
                    ..self.style.clone()
                };
                if let Some(range) = self.visit_range(node, style) {
                    self.code_blocks.push(MessageCodeBlockData {
                        start: range.start,
                        end: range.end,
                        language: code_language_of(node)
                            .map(|language| self.context.string(language)),
                    });
                }
            }
            "ul" | "ol" => self.visit_list(node, element, name == "ol"),
            "li" => self.visit_list_item(node),
            "span" if attribute(element, "data-mx-spoiler").is_some() => {
                let reason = attribute(element, "data-mx-spoiler").unwrap_or_default();
                self.visit_spoiler(node, dart_trim(&reason));
            }
            _ => {
                let style = self.inline_style(element, name);
                self.visit_children(node, style);
            }
        }
    }

    fn visit_children(&mut self, node: &NodeRef, style: Style) {
        let outer = std::mem::replace(&mut self.style, style);
        self.visit_all(node.children());
        self.style = outer;
    }

    /// Visits a block whose text gets a quote bar or code background, and
    /// returns the range of that text unless it is empty.
    fn visit_range(&mut self, node: &NodeRef, style: Style) -> Option<MessageRangeData> {
        self.append_block_break();
        let segment = self.segment;
        let start = self.buffer.len();
        self.visit_children(node, style);
        let end = self.buffer.len() - self.trailing_newlines;
        let start = if segment == self.segment { start } else { 0 };
        self.append_block_break();
        (start < end).then(|| MessageRangeData {
            start: offset(start),
            end: offset(end),
        })
    }

    fn visit_list(&mut self, node: &NodeRef, element: &ElementData, ordered: bool) {
        if self.lists.is_empty() {
            self.append_block_break();
        } else {
            self.append_newline();
        }
        let start = ordered
            .then(|| attribute(element, "start"))
            .flatten()
            .and_then(|start| dart_int_try_parse(&start));
        self.lists.push(ListContext {
            ordered,
            next_index: start.unwrap_or(1),
        });
        self.visit_children(node, self.style.clone());
        self.lists.pop();
        if self.lists.is_empty() {
            self.append_block_break();
        }
    }

    fn visit_list_item(&mut self, node: &NodeRef) {
        self.append_newline();
        let depth = self.lists.len().saturating_sub(1);
        let unordered = UNORDERED_LIST_MARKERS[depth % UNORDERED_LIST_MARKERS.len()];
        let marker = match self.lists.last_mut() {
            Some(list) if list.ordered => {
                let index = list.next_index;
                list.next_index = index.wrapping_add(1);
                format!("{index}.")
            }
            Some(_) => unordered.to_owned(),
            None => UNORDERED_LIST_MARKERS[0].to_owned(),
        };
        self.write(&utf16(&"  ".repeat(depth)));
        self.append_decoded_text(&format!("{marker} "));
        self.visit_children(node, self.style.clone());
        self.append_newline();
    }

    fn visit_spoiler(&mut self, node: &NodeRef, reason: &str) {
        if !reason.is_empty() {
            // Shown in front of the masked text, as Element does.
            let outer = self.style.clone();
            self.style.spoiler_label = true;
            self.append_decoded_text(&format!("({reason}) "));
            self.style = outer;
        }
        let spoiler = Rc::new(());
        self.spoiler_indexes
            .push((spoiler.clone(), offset(self.spoiler_reasons.len())));
        self.spoiler_reasons.push(reason.to_owned());
        let style = Style {
            spoiler: Some(spoiler),
            ..self.style.clone()
        };
        self.visit_children(node, style);
    }

    /// The style of the text inside `element`, an inline element.
    fn inline_style(&mut self, element: &ElementData, name: &str) -> Style {
        let mut style = self.style.clone();
        match name {
            "code" => style.code = true,
            // A script nested in another one stays part of the outer one,
            // which is rendered as a single raised or lowered piece.
            "sup" | "sub" if style.script.is_none() => {
                style.script = Some(self.script_count);
                style.superscript = name == "sup";
                self.script_count += 1;
            }
            "b" | "strong" => style.bold = true,
            "i" | "em" => style.italic = true,
            "u" | "ins" => style.underline = true,
            "del" | "s" | "strike" => style.strike = true,
            "a" => {
                let anchor = MessageAnchorData {
                    href: attribute(element, "href").map(|href| self.context.string(href)),
                    outer: style.anchor,
                };
                style.anchor = Some(self.context.anchors.borrow_mut().index_of(anchor));
            }
            "font" | "span" => {
                let color = color_of(attribute(element, "data-mx-color")).or_else(|| {
                    (name == "font")
                        .then(|| color_of(attribute(element, "color")))
                        .flatten()
                });
                style.color = color.or(style.color);
                style.background_color =
                    color_of(attribute(element, "data-mx-bg-color")).or(style.background_color);
            }
            _ => {}
        }
        style
    }

    /// The index of the current style's spoiler in the text since the last
    /// [`Self::take_markup`]. A spoiler that started before has no reason
    /// here, since the reason is already shown where the spoiler starts.
    fn current_spoiler_index(&mut self) -> Option<u32> {
        let spoiler = self.style.spoiler.as_ref()?;
        if let Some((_, index)) = self
            .spoiler_indexes
            .iter()
            .find(|(known, _)| Rc::ptr_eq(known, spoiler))
        {
            return Some(*index);
        }
        let index = offset(self.spoiler_reasons.len());
        self.spoiler_indexes.push((spoiler.clone(), index));
        self.spoiler_reasons.push(String::new());
        Some(index)
    }

    fn write(&mut self, units: &[u16]) {
        if units.is_empty() {
            return;
        }
        self.buffer.extend_from_slice(units);
        let newlines = units
            .iter()
            .rev()
            .take_while(|unit| **unit == NEWLINE)
            .count();
        self.trailing_newlines = if newlines == units.len() {
            self.trailing_newlines + newlines
        } else {
            newlines
        };
    }

    fn at_line_start(&self) -> bool {
        self.buffer.is_empty() || self.trailing_newlines > 0
    }

    fn append_text(&mut self, text: &str) {
        if self.style.preserve_whitespace {
            self.append_decoded_text(text);
        } else {
            self.append_decoded_text(&collapse_whitespace(text));
        }
    }

    fn append_decoded_text(&mut self, decoded: &str) {
        let mut text = decoded;
        // Whitespace at the start of a line is dropped like in a browser:
        // the source line break after a `<br />`, or between </p> and <p>,
        // which would also break the \n\n dedup in `append_block_break`.
        if !self.style.preserve_whitespace && text.starts_with(' ') && self.at_line_start() {
            text = &text[1..];
        }
        if text.is_empty() {
            return;
        }
        let start = self.buffer.len();
        self.write(&utf16(text));
        if !self.style.has_formatting() {
            return;
        }
        let spoiler = self.current_spoiler_index();
        let style = &self.style;
        let formatting = MessageStyleData {
            bold: style.bold,
            italic: style.italic,
            underline: style.underline,
            strike: style.strike,
            code: style.code,
            quote: style.quote,
            anchor: style.anchor,
            heading_level: style.heading_level,
            spoiler,
            spoiler_label: style.spoiler_label,
            color: style.color,
            background_color: style.background_color,
            script: style.script,
            superscript: style.superscript,
        };
        self.runs.push(Run {
            start: offset(start),
            end: offset(self.buffer.len()),
            style: self.context.styles.borrow_mut().index_of(formatting),
            spoiler,
            script: style.script,
            superscript: style.superscript,
        });
    }

    /// Only mxc images are rendered, since fetching other URLs would leak
    /// the reader's IP address; anything else falls back to its alt text.
    fn append_inline_image(&mut self, element: &ElementData) {
        let alt = image_alt_of(element);
        let ImageSource::Shown { url, is_emoticon } = image_source_of(element) else {
            self.append_decoded_text(&alt);
            return;
        };
        let spoiler = self.current_spoiler_index();
        self.images.push(MessageInlineImageData {
            offset: offset(self.buffer.len()),
            url,
            is_emoticon,
            alt,
            spoiler,
        });
        self.write(&[IMAGE_PLACEHOLDER]);
    }

    /// An `<hr>` takes an empty line of its own, on which the divider is
    /// painted; an empty line that already separates two blocks is reused
    /// unless it is the line of the previous `<hr>`.
    fn append_horizontal_rule(&mut self) {
        if self.trailing_newlines >= 2 && Some(self.buffer.len()) != self.rule_end {
            self.rules.push(offset(self.buffer.len() - 1));
        } else {
            if !self.at_line_start() {
                self.write(&[NEWLINE]);
            }
            self.rules.push(offset(self.buffer.len()));
            self.write(&[NEWLINE]);
        }
        self.rule_end = Some(self.buffer.len());
    }

    fn append_newline(&mut self) {
        if !self.at_line_start() {
            self.write(&[NEWLINE]);
        }
    }

    fn append_block_break(&mut self) {
        if self.buffer.is_empty()
            || Some(self.buffer.len()) == self.rule_end
            || self.trailing_newlines >= 2
        {
            return;
        }
        if self.trailing_newlines == 1 {
            self.write(&[NEWLINE]);
        } else {
            self.write(&[NEWLINE, NEWLINE]);
        }
    }

    /// The markup of the text visited since the last call.
    fn take_markup(&mut self) -> Taken {
        // A trailing `<hr>` keeps its empty line, the last line of the text.
        let min_length = self.rules.last().map_or(0, |rule| *rule as usize);
        let mut units = std::mem::take(&mut self.buffer);
        while units.len() > min_length && units.last() == Some(&NEWLINE) {
            units.pop();
        }
        let length = offset(units.len());
        let runs: Vec<_> = std::mem::take(&mut self.runs)
            .into_iter()
            .filter(|run| run.start < length)
            .map(|run| Run {
                end: run.end.min(length),
                ..run
            })
            .collect();
        let images: Vec<_> = std::mem::take(&mut self.images)
            .into_iter()
            .filter(|image| image.offset < length)
            .collect();
        let markup = MessageMarkupData {
            text: String::from_utf16_lossy(&units),
            quotes: std::mem::take(&mut self.quotes)
                .into_iter()
                .filter(|range| range.start < length)
                .map(|range| MessageRangeData {
                    start: range.start,
                    end: range.end.min(length),
                })
                .collect(),
            code_blocks: std::mem::take(&mut self.code_blocks)
                .into_iter()
                .filter(|block| block.start < length)
                .map(|block| MessageCodeBlockData {
                    end: block.end.min(length),
                    ..block
                })
                .collect(),
            spoilers: spoiler_ranges(&self.spoiler_reasons, &runs, &images),
            rules: std::mem::take(&mut self.rules)
                .into_iter()
                .filter(|rule| *rule <= length)
                .collect(),
            scripts: script_segments(&runs),
            runs: runs
                .iter()
                .map(|run| MessageRunData {
                    start: run.start,
                    end: run.end,
                    style: run.style,
                })
                .collect(),
            images,
        };

        self.segment += 1;
        self.trailing_newlines = 0;
        self.rule_end = None;
        self.spoiler_reasons.clear();
        self.spoiler_indexes.clear();
        self.current_spoiler_index();
        Taken { units, markup }
    }

    fn end_text_block(&mut self) {
        let taken = self.take_markup();
        if let Some(blocks) = &mut self.blocks {
            add_text_block(blocks, taken);
        }
    }

    /// The formatting of the elements around a block carries into it, most
    /// importantly a spoiler wrapping a quote or `<details>`.
    fn visit_block(&mut self, node: &NodeRef, name: &str) {
        self.end_text_block();
        let style = self.style.clone();
        let context = self.context;
        let block = match name {
            "table" => match table_of(context, node, &style) {
                Some(table) => Some(MessageBlockData::Table(table)),
                None => {
                    let text = markup_of(context, std::iter::once(node.clone()), &style);
                    if let Some(blocks) = &mut self.blocks {
                        add_text_block(blocks, text);
                    }
                    None
                }
            },
            "blockquote" => {
                let body = blocks_of(context, node.children(), &style);
                (!body.is_empty()).then_some(MessageBlockData::Quote(body))
            }
            _ => Some(MessageBlockData::Details(details_of(context, node, &style))),
        };
        if let (Some(blocks), Some(block)) = (&mut self.blocks, block) {
            blocks.push(block);
        }
    }
}

fn spoiler_ranges(
    reasons: &[String],
    runs: &[Run],
    images: &[MessageInlineImageData],
) -> Vec<MessageSpoilerData> {
    let mut ranges = Vec::new();
    for (index, reason) in reasons.iter().enumerate() {
        let index = offset(index);
        let extents = runs
            .iter()
            .filter(|run| run.spoiler == Some(index))
            .map(|run| (run.start, run.end))
            .chain(
                images
                    .iter()
                    .filter(|image| image.spoiler == Some(index))
                    .map(|image| (image.offset, image.offset + 1)),
            );
        let Some((start, end)) =
            extents.reduce(|whole, extent| (whole.0.min(extent.0), whole.1.max(extent.1)))
        else {
            continue;
        };
        ranges.push(MessageSpoilerData {
            index,
            start,
            end,
            reason: reason.clone(),
        });
    }
    ranges
}

fn script_segments(runs: &[Run]) -> Vec<MessageScriptData> {
    let mut segments: Vec<MessageScriptData> = Vec::new();
    for run in runs {
        let Some(index) = run.script else {
            continue;
        };
        match segments.last_mut() {
            Some(previous) if previous.index == index && previous.end == run.start => {
                previous.end = run.end;
            }
            _ => segments.push(MessageScriptData {
                index,
                start: run.start,
                end: run.end,
                superscript: run.superscript,
            }),
        }
    }
    segments
}

/// A paragraph with a quote is indented as a whole to make room for the
/// quote bar, so the text around a quote would be indented with it.
fn has_text_beside_quotes(taken: &Taken) -> bool {
    let mut quotes = taken.markup.quotes.clone();
    if quotes.is_empty() {
        return false;
    }
    quotes.sort_by_key(|quote| quote.start);
    let mut cursor = 0;
    for quote in quotes {
        let (start, end) = (quote.start as usize, quote.end as usize);
        if start > cursor && !dart_trim_units(&taken.units[cursor..start]).is_empty() {
            return true;
        }
        cursor = cursor.max(end);
    }
    !dart_trim_units(&taken.units[cursor.min(taken.units.len())..]).is_empty()
}

/// A single paragraph paints quote bars beside its lines but cannot indent
/// them, so nested quotes need blocks just like tables and `<details>`.
fn needs_blocks(nodes: impl Iterator<Item = NodeRef>, in_quote: bool) -> bool {
    for node in nodes {
        let Some(element) = node.as_element() else {
            continue;
        };
        let name = &*element.name.local;
        if DROPPED_ELEMENTS.contains(&name) {
            continue;
        }
        if name == "table"
            || name == "details"
            || name == "blockquote" && in_quote
            || needs_blocks(node.children(), in_quote || name == "blockquote")
        {
            return true;
        }
    }
    false
}

fn details_of(context: &Context, details: &NodeRef, style: &Style) -> MessageDetailsData {
    let content = content_hash(details);
    let occurrence = {
        let mut occurrences = context.details_occurrences.borrow_mut();
        let seen = occurrences.entry(content).or_insert(0);
        let occurrence = *seen;
        *seen += 1;
        occurrence
    };
    let summary = summary_of(context, details).and_then(|summary| {
        context
            .shown_summaries
            .borrow_mut()
            .push(std::ptr::from_ref(summary.data()));
        let taken = markup_of(context, summary.children(), style);
        (!dart_trim_units(&taken.units).is_empty()).then_some(taken.markup)
    });
    MessageDetailsData {
        identity: format!("{content:016x}:{occurrence}"),
        summary,
        body: blocks_of(context, details.children(), style),
    }
}

/// The first `<summary>` in `element` outside nested `<details>`.
fn summary_of(context: &Context, element: &NodeRef) -> Option<NodeRef> {
    for child in element.children() {
        let Some(name) = child.as_element().map(|element| &*element.name.local) else {
            continue;
        };
        if context.is_shown_summary(&child) {
            continue;
        }
        if name == "summary" {
            return Some(child);
        }
        if name == "details" || DROPPED_ELEMENTS.contains(&name) {
            continue;
        }
        if let Some(summary) = summary_of(context, &child) {
            return Some(summary);
        }
    }
    None
}

/// FNV-1a over everything in `node`, which is the same for the same content
/// from one start of the app to the next.
fn content_hash(node: &NodeRef) -> u64 {
    fn feed(hash: &mut u64, bytes: &[u8]) {
        for byte in bytes {
            *hash = (*hash ^ u64::from(*byte)).wrapping_mul(0x0000_0100_0000_01b3);
        }
        // Ends each part, so that no two sequences of parts read the same.
        *hash = (*hash ^ 0xff).wrapping_mul(0x0000_0100_0000_01b3);
    }
    fn walk(hash: &mut u64, node: &NodeRef) {
        for child in node.children() {
            match child.data() {
                NodeData::Text(text) => {
                    feed(hash, b"t");
                    feed(hash, text.borrow().as_bytes());
                }
                NodeData::Element(element) => {
                    feed(hash, b"e");
                    feed(hash, element.name.local.as_bytes());
                    for attribute in element.attrs.borrow().iter() {
                        feed(hash, attribute.name.local.as_bytes());
                        feed(hash, attribute.value.as_bytes());
                    }
                    walk(hash, &child);
                    feed(hash, b"/");
                }
                _ => {}
            }
        }
    }
    let mut hash = 0xcbf2_9ce4_8422_2325;
    walk(&mut hash, node);
    hash
}

fn table_of(context: &Context, table: &NodeRef, style: &Style) -> Option<MessageTableData> {
    let mut rows = Vec::new();
    let mut column_count = 0;
    for (section, section_name) in child_elements(table) {
        let is_header_row = section_name == "thead";
        for (row, row_name) in child_elements(&section) {
            if row_name != "tr" {
                continue;
            }
            let cells: Vec<_> = child_elements(&row)
                .filter(|(_, name)| name == "th" || name == "td")
                .map(|(cell, name)| MessageTableCellData {
                    markup: markup_of(context, cell.children(), style).markup,
                    is_header: is_header_row || name == "th",
                    align: cell.as_element().and_then(alignment_of),
                })
                .collect();
            if !cells.is_empty() {
                column_count = column_count.max(cells.len());
                rows.push(cells);
            }
        }
    }
    (!rows.is_empty()).then(|| MessageTableData {
        rows,
        column_count: offset(column_count),
    })
}

fn child_elements(node: &NodeRef) -> impl Iterator<Item = (NodeRef, String)> {
    node.children().filter_map(|child| {
        let name = child.as_element()?.name.local.to_string();
        Some((child, name))
    })
}

/// The column alignment of a Markdown table, which travels in `align`.
fn alignment_of(cell: &ElementData) -> Option<MessageCellAlignment> {
    let align = attribute(cell, "align")?;
    match dart_trim(&align).to_lowercase().as_str() {
        "left" => Some(MessageCellAlignment::Left),
        "center" => Some(MessageCellAlignment::Center),
        "right" => Some(MessageCellAlignment::Right),
        _ => None,
    }
}

/// What the `<code class="language-…">` of `pre` calls its language, if the
/// block is nothing but the text of such an element. Only these blocks are
/// highlighted: the language of code is never guessed.
fn code_language_of(pre: &NodeRef) -> Option<String> {
    let mut children = pre.children();
    let (code, None) = (children.next()?, children.next()) else {
        return None;
    };
    let element = code.as_element()?;
    if &*element.name.local != "code"
        || code
            .children()
            .any(|child| !matches!(child.data(), NodeData::Text(_)))
    {
        return None;
    }
    attribute(element, "class")
        .unwrap_or_default()
        .split(is_html_space)
        .find_map(|name| name.strip_prefix(LANGUAGE_CLASS))
        .map(str::to_owned)
}

/// What is shown for an `<img>`.
enum ImageSource {
    Shown {
        url: String,
        is_emoticon: bool,
    },
    /// Only mxc images are shown: fetching any other URL would tell its
    /// server who reads the message.
    AltText,
}

fn image_source_of(element: &ElementData) -> ImageSource {
    let Some(url) = attribute(element, "src").filter(|source| source.starts_with("mxc://")) else {
        return ImageSource::AltText;
    };
    // ruma's sanitizer drops `data-mx-emoticon`, so the `:shortcode:` alt or
    // title that MSC2545 senders also write counts as one.
    let is_emoticon = attribute(element, "data-mx-emoticon").is_some()
        || ["alt", "title"]
            .iter()
            .any(|name| is_shortcode(&attribute(element, name).unwrap_or_default()));
    ImageSource::Shown { url, is_emoticon }
}

fn image_alt_of(element: &ElementData) -> String {
    attribute(element, "alt")
        .or_else(|| attribute(element, "title"))
        .unwrap_or_default()
}

/// An attribute without a namespace, as HTML's own all are.
fn attribute(element: &ElementData, name: &str) -> Option<String> {
    element
        .attrs
        .borrow()
        .iter()
        .find(|attribute| attribute.name.ns.is_empty() && &*attribute.name.local == name)
        .map(|attribute| attribute.value.to_string())
}

/// A `#rrggbb` or `#rgb` color attribute as `0xRRGGBB`; Matrix allows
/// nothing else.
fn color_of(value: Option<String>) -> Option<u32> {
    let value = value?;
    let hex = dart_trim(&value).strip_prefix('#')?;
    if !hex.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return None;
    }
    match hex.len() {
        6 => u32::from_str_radix(hex, 16).ok(),
        3 => {
            let doubled: String = hex.chars().flat_map(|digit| [digit, digit]).collect();
            u32::from_str_radix(&doubled, 16).ok()
        }
        _ => None,
    }
}

/// Whether `text` is a `:shortcode:`, as MSC2545 writes the alt of an
/// emoticon.
fn is_shortcode(text: &str) -> bool {
    let Some(name) = text
        .strip_prefix(':')
        .and_then(|rest| rest.strip_suffix(':'))
    else {
        return false;
    };
    !name.is_empty() && !name.chars().any(|c| c == ':' || is_regexp_space(c))
}

fn is_html_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r' | '\x0C')
}

/// Runs of whitespace that HTML collapses become one space each.
fn collapse_whitespace(text: &str) -> String {
    let mut collapsed = String::with_capacity(text.len());
    let mut in_space = false;
    for c in text.chars() {
        if is_html_space(c) {
            if !in_space {
                collapsed.push(' ');
            }
            in_space = true;
        } else {
            collapsed.push(c);
            in_space = false;
        }
    }
    collapsed
}

/// What Dart's `String.trim` takes off, which is what decided so far
/// whether a text is empty.
fn is_dart_whitespace(unit: u32) -> bool {
    matches!(
        unit,
        0x09..=0x0D
            | 0x20
            | 0x85
            | 0xA0
            | 0x1680
            | 0x2000..=0x200A
            | 0x2028
            | 0x2029
            | 0x202F
            | 0x205F
            | 0x3000
            | 0xFEFF
    )
}

/// What `\s` of a Dart `RegExp` matches.
fn is_regexp_space(c: char) -> bool {
    c != '\u{85}' && is_dart_whitespace(u32::from(c))
}

fn dart_trim(text: &str) -> &str {
    text.trim_matches(|c| is_dart_whitespace(u32::from(c)))
}

fn dart_trim_units(units: &[u16]) -> &[u16] {
    let is_space = |unit: &u16| is_dart_whitespace(u32::from(*unit));
    let start = units
        .iter()
        .position(|unit| !is_space(unit))
        .unwrap_or(units.len());
    let end = units
        .iter()
        .rposition(|unit| !is_space(unit))
        .map_or(start, |last| last + 1);
    &units[start..end]
}

/// Dart's `int.tryParse`, which read the `start` of a list so far: decimal
/// or `0x` hexadecimal, with a sign and whitespace around it.
fn dart_int_try_parse(source: &str) -> Option<i64> {
    let source = dart_trim(source);
    let (negative, digits) = match source.as_bytes().first()? {
        b'-' => (true, &source[1..]),
        b'+' => (false, &source[1..]),
        _ => (false, source),
    };
    if digits == "0" {
        return Some(0);
    }
    let hexadecimal = digits
        .strip_prefix("0x")
        .or_else(|| digits.strip_prefix("0X"));
    let (digits, radix) = match hexadecimal {
        Some(digits) => (digits, 16),
        None => (digits, 10),
    };
    if digits.is_empty() || !digits.bytes().all(|digit| digit.is_ascii_hexdigit()) {
        return None;
    }
    let magnitude = u64::from_str_radix(digits, radix).ok()?;
    if negative {
        0i64.checked_sub_unsigned(magnitude)
    } else if radix == 16 {
        // A hexadecimal literal is read as the 64 bits it spells.
        Some(magnitude.cast_signed())
    } else {
        i64::try_from(magnitude).ok()
    }
}

fn utf16(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
}

/// An offset into the text of a message, which an event's size bounds far
/// below what `u32` holds.
fn offset(units: usize) -> u32 {
    u32::try_from(units).unwrap_or(u32::MAX)
}

#[cfg(test)]
#[path = "document_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "document_size_tests.rs"]
mod size_tests;
