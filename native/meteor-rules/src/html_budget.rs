//! Parsing of message HTML within a budget.
//!
//! A room member chooses the HTML of a message, and the tree it parses to is
//! not bounded by its size: every level of nesting is a level of recursion
//! for whoever walks, serializes or drops the tree, and misnested formatting
//! tags make the parser create them anew for each following paragraph. So
//! the tree is measured while it grows, and parsing stops once it is over
//! budget. Such HTML is not shown at all, the message keeps its plain body.
//!
//! Dart parses no message HTML: it lays out the document of
//! [`crate::document`], which is read off a tree parsed here.

use html5ever::{
    Attribute, ExpandedName, ParseOpts, Parser, QualName, local_name, ns, parse_fragment,
    tendril::{StrTendril, TendrilSink},
    tree_builder::{ElementFlags, NodeOrText, QuirksMode, TreeSink},
};
use ruma::html::{Html, NodeRef};
use std::{borrow::Cow, cell::Cell};

/// The size limit of an event, which no HTML inside one reaches.
pub const MAX_BYTES: usize = 65_536;
/// More than any HTML within [`MAX_BYTES`] has, unless the parser multiplies
/// its elements.
pub const MAX_ELEMENTS: usize = 10_000;
/// The nesting the Matrix specification allows.
pub const MAX_DEPTH: usize = 100;

/// How much is parsed before looking at the budget again. A few tags fit,
/// which bounds how far past the budget the tree gets.
const STEP_BYTES: usize = 64;

/// The tree of `raw`, or `None` when it is over budget.
pub fn parse(raw: &str) -> Option<Html> {
    if raw.len() > MAX_BYTES {
        return None;
    }
    let mut parser = fragment_parser();
    feed(&mut parser, raw);
    parser.finish()
}

fn fragment_parser() -> Parser<BudgetedSink> {
    // The context `Html::parse` uses.
    let parser = parse_fragment(
        BudgetedSink::default(),
        ParseOpts::default(),
        QualName::new(None, ns!(html), local_name!("div")),
        Vec::new(),
        true,
    );
    // The context and the root of the fragment are not the message's.
    parser.tokenizer.sink.sink.elements.set(0);
    parser
}

/// Parses `raw` as far as the budget lasts.
fn feed(parser: &mut Parser<BudgetedSink>, raw: &str) {
    let mut rest = raw;
    while !rest.is_empty() && !parser.tokenizer.sink.sink.is_over_budget() {
        let (step, after) = rest.split_at(rest.floor_char_boundary(STEP_BYTES));
        parser.process(StrTendril::from_slice(step));
        rest = after;
    }
}

/// Builds an [`Html`] and measures it.
#[derive(Default)]
struct BudgetedSink {
    html: Html,
    elements: Cell<usize>,
    deepest: Cell<usize>,
}

impl BudgetedSink {
    fn is_over_budget(&self) -> bool {
        self.elements.get() > MAX_ELEMENTS || self.deepest.get() > MAX_DEPTH
    }

    /// Notes the depth of an element that becomes a child of `parent`.
    ///
    /// Where the tree builder moves a subtree, for misnested formatting or
    /// tables, it ends up no deeper than it was, so measuring each element
    /// as it is inserted finds the deepest.
    fn note_child_of(&self, parent: &NodeRef, child: &NodeOrText<NodeRef>) {
        self.note_depth(depth_of(parent) + 1, child);
    }

    fn note_sibling_of(&self, sibling: &NodeRef, new_node: &NodeOrText<NodeRef>) {
        self.note_depth(depth_of(sibling), new_node);
    }

    fn note_depth(&self, depth: usize, node: &NodeOrText<NodeRef>) {
        if matches!(node, NodeOrText::AppendNode(_)) {
            self.deepest.set(self.deepest.get().max(depth));
        }
    }
}

/// How many elements of the message `node` is in, itself included. An
/// element not in the tree yet counts as one at the top.
fn depth_of(node: &NodeRef) -> usize {
    if is_above_the_message(node) {
        return 0;
    }
    let mut depth = 1;
    let mut ancestor = node.parent();
    while let Some(node) = ancestor {
        depth += 1;
        ancestor = node.parent();
    }
    depth
}

/// Whether `node` is the document or the root of the fragment, which is the
/// only `html` element in one and which `NodeRef::parent` does not go up to.
fn is_above_the_message(node: &NodeRef) -> bool {
    node.as_element()
        .is_none_or(|element| element.name.local == local_name!("html"))
}

impl TreeSink for BudgetedSink {
    type Handle = NodeRef;
    type Output = Option<Html>;
    type ElemName<'a> = ExpandedName<'a>;

    fn finish(self) -> Self::Output {
        (!self.is_over_budget()).then(|| self.html.finish())
    }

    fn parse_error(&self, msg: Cow<'static, str>) {
        self.html.parse_error(msg);
    }

    fn get_document(&self) -> Self::Handle {
        self.html.get_document()
    }

    fn elem_name<'a>(&'a self, target: &'a Self::Handle) -> Self::ElemName<'a> {
        self.html.elem_name(target)
    }

    fn create_element(
        &self,
        name: QualName,
        attrs: Vec<Attribute>,
        flags: ElementFlags,
    ) -> Self::Handle {
        self.elements.set(self.elements.get() + 1);
        self.html.create_element(name, attrs, flags)
    }

    fn create_comment(&self, text: StrTendril) -> Self::Handle {
        self.html.create_comment(text)
    }

    fn create_pi(&self, target: StrTendril, data: StrTendril) -> Self::Handle {
        self.html.create_pi(target, data)
    }

    fn append(&self, parent: &Self::Handle, child: NodeOrText<Self::Handle>) {
        self.note_child_of(parent, &child);
        self.html.append(parent, child);
    }

    fn append_based_on_parent_node(
        &self,
        element: &Self::Handle,
        prev_element: &Self::Handle,
        child: NodeOrText<Self::Handle>,
    ) {
        // Which of the two it becomes is not for this sink to see, and they
        // are as deep unless the table was moved.
        self.note_sibling_of(element, &child);
        self.note_child_of(prev_element, &child);
        self.html
            .append_based_on_parent_node(element, prev_element, child);
    }

    fn append_doctype_to_document(
        &self,
        name: StrTendril,
        public_id: StrTendril,
        system_id: StrTendril,
    ) {
        self.html
            .append_doctype_to_document(name, public_id, system_id);
    }

    fn get_template_contents(&self, target: &Self::Handle) -> Self::Handle {
        self.html.get_template_contents(target)
    }

    fn same_node(&self, x: &Self::Handle, y: &Self::Handle) -> bool {
        self.html.same_node(x, y)
    }

    fn set_quirks_mode(&self, mode: QuirksMode) {
        self.html.set_quirks_mode(mode);
    }

    fn append_before_sibling(&self, sibling: &Self::Handle, new_node: NodeOrText<Self::Handle>) {
        self.note_sibling_of(sibling, &new_node);
        self.html.append_before_sibling(sibling, new_node);
    }

    fn add_attrs_if_missing(&self, target: &Self::Handle, attrs: Vec<Attribute>) {
        self.html.add_attrs_if_missing(target, attrs);
    }

    fn remove_from_parent(&self, target: &Self::Handle) {
        self.html.remove_from_parent(target);
    }

    fn reparent_children(&self, node: &Self::Handle, new_parent: &Self::Handle) {
        self.html.reparent_children(node, new_parent);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn nested(depth: usize) -> String {
        format!("{}x{}", "<div>".repeat(depth), "</div>".repeat(depth))
    }

    /// Formatting left open in a paragraph, which the parser opens again in
    /// every paragraph after it: `formats * paragraphs` elements from
    /// `formats + paragraphs` tags.
    fn reopened_formatting(formats: usize, paragraphs: usize) -> String {
        let formats: String = (0..formats).map(|n| format!("<b class={n}>")).collect();
        format!("<p>{formats}{}", "<p>x".repeat(paragraphs))
    }

    fn deepest_element(html: &Html) -> usize {
        let mut deepest = 0;
        let mut pending: Vec<_> = html.children().map(|node| (node, 1)).collect();
        while let Some((node, depth)) = pending.pop() {
            if node.as_element().is_some() {
                deepest = deepest.max(depth);
            }
            pending.extend(node.children().map(|child| (child, depth + 1)));
        }
        deepest
    }

    /// Tag soup that reaches the tree builder's misnesting rules, the same
    /// for every run.
    fn tag_soup(seed: u64, tags: usize) -> String {
        const NAMES: [&str; 13] = [
            "b",
            "i",
            "a",
            "p",
            "div",
            "table",
            "tr",
            "td",
            "li",
            "ul",
            "blockquote",
            "nobr",
            "form",
        ];
        let mut state = seed;
        let mut soup = String::new();
        for _ in 0..tags {
            state = state
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            let name = NAMES[(state >> 33) as usize % NAMES.len()];
            match (state >> 20) % 4 {
                0 => soup.push_str(&format!("</{name}>")),
                1 => soup.push_str("é&amp;"),
                _ => soup.push_str(&format!("<{name}>")),
            }
        }
        soup
    }

    #[test]
    fn html_within_budget_parses_as_ruma_parses_it() {
        let long_text = "é&amp;&lt;x&gt;".repeat(200);
        for raw in [
            "<p>a <b>b</b><br>c</p>",
            "<table><tr><td>1<td>2</table><ul><li>a<li>b</ul>",
            long_text.as_str(),
            &reopened_formatting(3, 20),
            &tag_soup(1, 120),
        ] {
            assert_eq!(
                parse(raw).map(|html| html.to_string()),
                Some(Html::parse(raw).to_string()),
                "{raw}"
            );
        }
    }

    #[test]
    fn nesting_is_allowed_up_to_the_budget() {
        assert!(parse(&nested(MAX_DEPTH)).is_some());
        assert!(parse(&nested(MAX_DEPTH + 1)).is_none());
    }

    #[test]
    fn elements_a_closed_form_leaves_open_count_as_nested_in_it() {
        let still_open = "<form><div></form>";

        assert!(parse(&still_open.repeat(MAX_DEPTH / 2)).is_some());
        assert!(parse(&still_open.repeat(MAX_DEPTH / 2 + 1)).is_none());
    }

    #[test]
    fn nesting_as_deep_as_an_event_can_hold_is_refused() {
        let raw = "<div>".repeat(MAX_BYTES / "<div>".len());

        assert!(parse(&raw).is_none());
    }

    #[test]
    fn elements_are_allowed_up_to_the_budget() {
        let within = "<br>".repeat(MAX_ELEMENTS);
        let over = "<br>".repeat(MAX_ELEMENTS + 1);
        assert!(over.len() <= MAX_BYTES);

        assert!(parse(&within).is_some());
        assert!(parse(&over).is_none());
    }

    #[test]
    fn elements_the_parser_multiplies_count() {
        let raw = reopened_formatting(50, 400);
        assert!(raw.len() < MAX_BYTES / 10);

        assert!(parse(&reopened_formatting(50, 100)).is_some());
        assert!(parse(&raw).is_none());
    }

    #[test]
    fn parsing_stops_soon_after_the_budget_is_spent() {
        let raw = reopened_formatting(MAX_DEPTH - 10, 5_000);
        let mut parser = fragment_parser();

        feed(&mut parser, &raw);

        let elements = parser.tokenizer.sink.sink.elements.get();
        assert!(elements > MAX_ELEMENTS);
        assert!(elements < MAX_ELEMENTS + MAX_ELEMENTS / 5, "{elements}");
    }

    #[test]
    fn html_longer_than_an_event_is_refused() {
        assert!(parse(&"x".repeat(MAX_BYTES)).is_some());
        assert!(parse(&"x".repeat(MAX_BYTES + 1)).is_none());
    }

    #[test]
    fn the_length_of_html_is_counted_in_utf8_bytes() {
        for (character, bytes) in [("é", 2), ("汉", 3), ("😀", 4)] {
            assert_eq!(character.len(), bytes);
            let fitting = character.repeat(MAX_BYTES / bytes);
            let filled = format!("{fitting}{}", "a".repeat(MAX_BYTES % bytes));
            assert_eq!(filled.len(), MAX_BYTES);

            assert!(parse(&filled).is_some(), "{character}");
            assert!(parse(&format!("{filled}a")).is_none(), "{character}");
            assert!(parse(&format!("a{filled}")).is_none(), "{character}");
        }
    }

    #[test]
    fn elements_the_parser_clones_while_closing_misnested_formatting_count() {
        // Each </b> leaves a second <b> inside the paragraph: three elements
        // from two start tags.
        let repaired = "<b><p></b></p>";
        let Some(html) = parse(repaired) else {
            panic!("{repaired} is within the budget");
        };
        assert_eq!(html.to_string(), "<b></b><p><b></b></p>");

        assert!(parse(&repaired.repeat(MAX_ELEMENTS / 3)).is_some());
        let too_many = repaired.repeat(MAX_ELEMENTS * 2 / 5);
        assert!(too_many.matches('<').count() / 2 < MAX_ELEMENTS);
        assert!(parse(&too_many).is_none());
    }

    #[test]
    fn a_message_whose_formatting_the_parser_clones_shows_its_plain_body() {
        let too_many = "<b><p></b></p>".repeat(MAX_ELEMENTS * 2 / 5);

        assert_eq!(
            crate::html::sanitized_message_html(&too_many, ruma::html::RemoveReplyFallback::No),
            None
        );
    }

    #[test]
    fn a_tree_is_never_deeper_than_measured() {
        for seed in 0..200 {
            let raw = tag_soup(seed, 150);
            let mut parser = fragment_parser();
            parser.process(StrTendril::from_slice(&raw));
            let measured = parser.tokenizer.sink.sink.deepest.get();
            let Some(html) = parser.finish() else {
                continue;
            };

            assert!(deepest_element(&html) <= measured, "{raw}");
        }
    }
}
