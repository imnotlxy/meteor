//! How large the document of a message gets. A room member chooses the
//! HTML, so its document must not grow faster than the HTML does: a string
//! is in it as often as it is in the HTML, however many runs or elements the
//! parser makes of it.

use crate::html::{ShownHtml, shown_message_html};
use ruma::html::RemoveReplyFallback;

/// What a byte of shown HTML costs at most in the encoded document. Two
/// things come close to it. One is text that is not in the HTML at all: an
/// item of a list nested as deep as the budget allows is `<li></li>` and
/// starts a line with two spaces for each list around it. The other is a
/// run with a formatting no other run has, which `<sup>a</sup>` is, when
/// every other formatting applies to it too.
const BYTES_PER_HTML_BYTE: usize = 32;
/// The document of an empty message and its first block.
const BASE_BYTES: usize = 128;

fn shown(raw: &str) -> ShownHtml {
    match shown_message_html(raw, RemoveReplyFallback::No) {
        Some(shown) => shown,
        None => panic!("over the budget: {}…", &raw[..raw.len().min(80)]),
    }
}

fn encoded(shown: &ShownHtml) -> String {
    serde_json::to_string(&shown.document).unwrap_or_default()
}

fn assert_in_proportion(name: &str, raw: &str) {
    let shown = shown(raw);
    let size = encoded(&shown).len();
    let bound = BYTES_PER_HTML_BYTE * shown.html.len() + BASE_BYTES;
    assert!(
        size <= bound,
        "{name}: a document of {size} bytes for {} bytes of HTML, {} as sent",
        shown.html.len(),
        raw.len()
    );
}

fn occurrences(haystack: &str, needle: &str) -> usize {
    haystack.matches(needle).count()
}

fn long_url(bytes: usize) -> String {
    format!("https://example.org/{}", "u".repeat(bytes))
}

/// An element the sanitizer unwraps, inside which the parser lets a
/// paragraph stand in a paragraph. What is left when it is gone is parsed
/// again with the inner paragraphs ending the outer one, and with it the
/// formatting that was open there, which the parser then opens anew in each.
const UNWRAPPED: &str = "object";

#[test]
fn a_link_around_many_runs_is_in_the_document_once() {
    let url = long_url(8_000);
    let raw = format!("<a href=\"{url}\">{}</a>", "<b>a</b>b".repeat(1_000));
    let shown = shown(&raw);

    assert_eq!(occurrences(&shown.html, &url), 1);
    assert_eq!(occurrences(&encoded(&shown), &url), 1);
    assert_in_proportion("a link around many runs", &raw);
}

#[test]
fn a_link_the_parser_opens_anew_in_each_paragraph_is_in_the_document_once() {
    let url = long_url(4_000);
    let raw = format!(
        "<p><a href=\"{url}\"><{UNWRAPPED}><p>x</p>{}</{UNWRAPPED}></a></p>",
        "<p>x</p>".repeat(1_000)
    );
    let shown = shown(&raw);

    assert_eq!(occurrences(&shown.html, &url), 1);
    assert_eq!(occurrences(&encoded(&shown), &url), 1);
    assert_in_proportion("a link opened anew in each paragraph", &raw);
}

#[test]
fn the_language_of_code_the_parser_opens_anew_in_each_block_is_in_the_document_once() {
    let language = "l".repeat(8_000);
    let raw = format!(
        "<p><code class=\"language-{language}\"><{UNWRAPPED}><p>x</p>{}</{UNWRAPPED}></code></p>",
        "<pre>x</pre>".repeat(1_000)
    );
    let shown = shown(&raw);

    assert_eq!(occurrences(&shown.html, &language), 1);
    assert!(occurrences(&encoded(&shown), &language) <= 1);
    assert_in_proportion("code opened anew in each block", &raw);
}

#[test]
fn links_inside_one_another_are_each_in_the_document_once() {
    let urls: Vec<_> = (0..12)
        .map(|n| format!("https://example.org/{n}/{}", "u".repeat(2_000)))
        .collect();
    let opened: String = urls
        .iter()
        .map(|url| format!("<a href=\"{url}\"><table><tr><td>"))
        .collect();
    let raw = format!("{opened}{}", "<b>a</b>b".repeat(1_000));
    let shown = shown(&raw);
    let document = encoded(&shown);

    for url in &urls {
        assert_eq!(occurrences(&shown.html, url), 1);
        assert_eq!(occurrences(&document, url), 1);
    }
    assert_in_proportion("links inside one another", &raw);
}

#[test]
fn every_formatting_at_once_around_many_runs_stays_in_proportion() {
    let around = "<h6><blockquote><b><i><u><s><code><sup>\
        <a href=\"https://example.org\">\
        <font data-mx-color=\"#123456\" data-mx-bg-color=\"#654321\">";
    for (name, runs) in [
        ("runs apart", "a<br>".repeat(9_000)),
        ("runs side by side", "<span>a</span>b".repeat(3_000)),
    ] {
        assert_in_proportion(name, &format!("{around}{runs}"));
    }
}

#[test]
fn a_formatting_of_its_own_for_every_run_stays_in_proportion() {
    let around = "<h6><blockquote><b><i><u><s><code>\
        <font data-mx-color=\"#123456\" data-mx-bg-color=\"#654321\">";
    let scripts = "<sup>a</sup>".repeat(4_000);
    let colors: String = (0..1_500)
        .map(|n| format!("<font color=\"#{n:06x}\">a</font>"))
        .collect();
    let spoilers = "<span data-mx-spoiler>a</span>".repeat(1_500);
    let links: String = (0..1_500)
        .map(|n| format!("<a href=\"https://example.org/{n}\">a</a>"))
        .collect();
    let scripts_in_everything = format!(
        "<a href=\"https://example.org\"><span data-mx-spoiler>{}",
        "<sup>a</sup>".repeat(4_000)
    );
    for (name, runs) in [
        ("scripts", scripts),
        ("colors", colors),
        ("spoilers", spoilers),
        ("links", links),
        ("scripts in a link and a spoiler", scripts_in_everything),
    ] {
        assert_in_proportion(name, &format!("{around}{runs}"));
    }
}

#[test]
fn formatting_left_open_over_many_paragraphs_stays_in_proportion() {
    let formats: String = (0..60).map(|n| format!("<b class={n}>")).collect();
    let raw = format!("<p>{formats}{}", "<p>x".repeat(150));

    assert_in_proportion("formatting left open", &raw);
}

#[test]
fn many_small_nodes_stay_in_proportion() {
    let nested_lists = format!("{}{}", "<ul>".repeat(98), "<li>".repeat(6_000));
    let formatted_items = format!("<b>{}{}", "<ul>".repeat(97), "<li>".repeat(6_000));
    let numbered = format!(
        "<b><ol start=\"-9223372036854775808\">{}",
        "<li>".repeat(6_000)
    );
    let cells = format!("<table><tr>{}", "<td>".repeat(6_000));
    let rows = format!("<table>{}", "<tr><th align=right>".repeat(1_800));
    let details = "<details>a</details>".repeat(3_000);
    let summaries = "<details><summary>a</summary></details>".repeat(1_500);
    let quotes = format!("a{}", "<blockquote>a</blockquote>".repeat(2_400));
    let nested_quotes = format!("{}a", "<blockquote>a".repeat(98));
    let images = "<img src=\"mxc://a/b\" alt=\":a:\">".repeat(2_000);
    let spoilers = "<span data-mx-spoiler=\"r\">a</span>".repeat(1_800);
    for (name, raw) in [
        ("rules", "<hr>".repeat(9_000)),
        ("line breaks", "a<br>".repeat(9_000)),
        ("items of nested lists", nested_lists),
        ("formatted items of nested lists", formatted_items),
        ("numbered items", numbered),
        ("cells", cells),
        ("rows", rows),
        ("details", details),
        ("summaries", summaries),
        ("quotes", quotes),
        ("quotes inside one another", nested_quotes),
        ("code blocks", "<pre>a</pre>".repeat(5_000)),
        ("images", images),
        ("spoilers", spoilers),
        ("control characters", "\u{1}".repeat(60_000)),
    ] {
        assert_in_proportion(name, &raw);
    }
}
