use super::*;
use serde_json::{Value, json};

/// The document of `html` as it is encoded.
fn encoded(html: &str) -> Value {
    match document_of_shown_html(html).map(serde_json::to_value) {
        Some(Ok(document)) => document,
        other => panic!("{html} has no document: {other:?}"),
    }
}

/// The document of `html` with what its runs and code blocks point at
/// written out where they point at it: a run with its formatting and the
/// `href` of every `<a>` around it, the outermost first, and a code block
/// with its language.
fn document(html: &str) -> Value {
    let mut document = encoded(html);
    let tables = document.clone();
    written_out(&mut document["blocks"], &tables);
    document
}

fn written_out(value: &mut Value, tables: &Value) {
    match value {
        Value::Array(items) => {
            for item in items {
                written_out(item, tables);
            }
        }
        Value::Object(fields) => {
            for (name, field) in fields.iter_mut() {
                match name.as_str() {
                    "runs" => {
                        for run in field.as_array_mut().into_iter().flatten() {
                            *run = run_written_out(run, tables);
                        }
                    }
                    "codeBlocks" => {
                        for block in field.as_array_mut().into_iter().flatten() {
                            if let Some(language) = block.get("language").cloned() {
                                block["language"] = string_of(tables, &language);
                            }
                        }
                    }
                    _ => written_out(field, tables),
                }
            }
        }
        _ => {}
    }
}

fn index_of(index: &Value) -> usize {
    match index.as_u64().map(usize::try_from) {
        Some(Ok(index)) => index,
        _ => panic!("{index} is no index"),
    }
}

fn string_of(tables: &Value, index: &Value) -> Value {
    tables["strings"][index_of(index)].clone()
}

fn run_written_out(run: &Value, tables: &Value) -> Value {
    let mut written = tables["styles"][index_of(&run[2])].clone();
    assert!(written.is_object(), "{run} has a style in {tables}");
    written["start"] = run[0].clone();
    written["end"] = run[1].clone();
    let mut anchors = Vec::new();
    let mut next = written
        .as_object_mut()
        .and_then(|style| style.remove("anchor"));
    while let Some(index) = next {
        let anchor = &tables["anchors"][index_of(&index)];
        anchors.insert(
            0,
            anchor
                .get("href")
                .map_or(Value::Null, |href| string_of(tables, href)),
        );
        next = anchor.get("outer").cloned();
    }
    if !anchors.is_empty() {
        written["anchors"] = Value::Array(anchors);
    }
    written
}

/// The only block of a message that is one paragraph.
fn paragraph(html: &str) -> Value {
    let document = document(html);
    assert_eq!(
        document["blocks"].as_array().map(Vec::len),
        Some(1),
        "{document}"
    );
    document["blocks"][0]["text"].clone()
}

#[test]
fn a_run_says_only_what_applies_to_it() {
    assert_eq!(
        paragraph(
            "Some <strong>bold</strong> and <a href=\"https://example.org\"><em>link</em></a>"
        ),
        json!({
            "text": "Some bold and link",
            "runs": [
                {"start": 5, "end": 9, "bold": true},
                {"start": 14, "end": 18, "italic": true, "anchors": ["https://example.org"]},
            ],
        })
    );
}

#[test]
fn text_without_formatting_has_no_runs() {
    assert_eq!(
        paragraph("<p> a  b \n c</p>\n<p>d</p>"),
        json!({"text": "a b c\n\nd"})
    );
}

#[test]
fn offsets_count_utf16_code_units() {
    assert_eq!(
        paragraph("😀 <b>𝒳</b> 中<i>x</i>"),
        json!({
            "text": "😀 𝒳 中x",
            "runs": [
                {"start": 3, "end": 5, "bold": true},
                {"start": 7, "end": 8, "italic": true},
            ],
        })
    );
}

#[test]
fn anchors_are_listed_from_the_outermost_and_one_without_href_is_null() {
    let markup = paragraph("<a>none</a> <a href=\"matrix:u/a:b.c\">user</a>");

    assert_eq!(markup["runs"][0]["anchors"], json!([null]));
    assert_eq!(markup["runs"][1]["anchors"], json!(["matrix:u/a:b.c"]));
}

#[test]
fn a_spoiler_has_its_reason_in_front_and_its_extent() {
    assert_eq!(
        paragraph("<span data-mx-spoiler=\" plot \">the <b>end</b></span>!"),
        json!({
            "text": "(plot) the end!",
            "runs": [
                {"start": 0, "end": 7, "spoilerLabel": true},
                {"start": 7, "end": 11, "spoiler": 0},
                {"start": 11, "end": 14, "bold": true, "spoiler": 0},
            ],
            "spoilers": [{"index": 0, "start": 7, "end": 14, "reason": "plot"}],
        })
    );
}

#[test]
fn a_spoiler_around_a_block_goes_on_in_it_without_its_reason() {
    let document =
        document("<span data-mx-spoiler=\"why\">a<blockquote>b</blockquote></span><table></table>");

    assert_eq!(
        document["blocks"],
        json!([
            {"text": {
                "text": "(why) a",
                "runs": [
                    {"start": 0, "end": 6, "spoilerLabel": true},
                    {"start": 6, "end": 7, "spoiler": 0},
                ],
                "spoilers": [{"index": 0, "start": 6, "end": 7, "reason": "why"}],
            }},
            {"quote": [{"text": {
                "text": "b",
                "runs": [{"start": 0, "end": 1, "spoiler": 0}],
                "spoilers": [{"index": 0, "start": 0, "end": 1, "reason": ""}],
            }}]},
        ])
    );
}

#[test]
fn only_mxc_images_take_a_place_in_the_text() {
    assert_eq!(
        paragraph(
            "<img src=\"mxc://example.org/a\" alt=\":wave:\"> \
             <img src=\"https://example.org/a.png\" alt=\"remote\">"
        ),
        json!({
            "text": "\u{fffc} remote",
            "images": [
                {"offset": 0, "url": "mxc://example.org/a", "alt": ":wave:", "isEmoticon": true},
            ],
        })
    );
}

#[test]
fn a_code_block_names_the_language_of_its_only_code_element() {
    let named = paragraph("<pre><code class=\"x language-rust\">let a;\n</code></pre>");
    let mixed = paragraph("<pre><code class=\"language-rust\">a<b>b</b></code></pre>");

    assert_eq!(named["text"], "let a;");
    assert_eq!(
        named["codeBlocks"],
        json!([{"start": 0, "end": 6, "language": "rust"}])
    );
    assert_eq!(mixed["codeBlocks"], json!([{"start": 0, "end": 2}]));
}

#[test]
fn lists_are_numbered_from_their_start_and_nested_ones_indented() {
    assert_eq!(
        paragraph("<ol start=\"5\"><li>a</li><li>b<ul><li>c</li></ul></li></ol>")["text"],
        "5. a\n6. b\n  ◦ c"
    );
}

#[test]
fn the_start_of_a_list_is_read_as_dart_read_it() {
    for (source, start) in [
        (" 7 ", Some(7)),
        ("+3", Some(3)),
        ("-2", Some(-2)),
        ("0x10", Some(16)),
        ("-0", Some(0)),
        ("9223372036854775807", Some(i64::MAX)),
        ("-9223372036854775808", Some(i64::MIN)),
        ("0xffffffffffffffff", Some(-1)),
        ("9223372036854775808", None),
        ("0x", None),
        ("1.5", None),
        ("+-1", None),
        ("", None),
        ("  ", None),
    ] {
        assert_eq!(dart_int_try_parse(source), start, "{source:?}");
    }
}

#[test]
fn a_rule_takes_an_empty_line_of_its_own() {
    assert_eq!(
        paragraph("<p>a</p><hr><p>b</p>"),
        json!({"text": "a\n\nb", "rules": [2]})
    );
    // The last line of the text, which is not trimmed off as other breaks are.
    assert_eq!(paragraph("a<hr>"), json!({"text": "a\n", "rules": [2]}));
}

#[test]
fn scripts_nested_in_one_another_are_one_segment() {
    assert_eq!(
        paragraph("x<sup>a<sub>b</sub></sup><sub>c</sub>")["scripts"],
        json!([
            {"index": 0, "start": 1, "end": 3, "superscript": true},
            {"index": 1, "start": 3, "end": 4},
        ])
    );
}

#[test]
fn colors_are_read_from_six_or_three_hex_digits() {
    let markup = paragraph(
        "<span data-mx-color=\"#0a1B2c\" data-mx-bg-color=\" #fa0 \">a</span>\
         <font color=\"#123\">b</font><span data-mx-color=\"red\">c</span>",
    );

    assert_eq!(
        markup["runs"],
        json!([
            {"start": 0, "end": 1, "color": 0x0a_1b2c, "backgroundColor": 0xff_aa00},
            {"start": 1, "end": 2, "color": 0x11_2233},
        ])
    );
}

#[test]
fn a_quote_alone_stays_in_its_paragraph() {
    assert_eq!(
        paragraph("<blockquote>quoted</blockquote>"),
        json!({
            "text": "quoted",
            "runs": [{"start": 0, "end": 6, "quote": true}],
            "quotes": [{"start": 0, "end": 6}],
        })
    );
}

#[test]
fn text_beside_a_quote_makes_the_quote_a_block() {
    assert_eq!(
        document("before<blockquote>quoted</blockquote>after")["blocks"],
        json!([
            {"text": {"text": "before"}},
            {"quote": [{"text": {"text": "quoted"}}]},
            {"text": {"text": "after"}},
        ])
    );
}

#[test]
fn a_table_has_its_rows_with_header_cells_and_alignment() {
    assert_eq!(
        document(
            "<table><thead><tr><th>A</th></tr></thead>\
             <tbody><tr><td align=\"right\"><b>1</b></td><td>2</td></tr></tbody></table>"
        )["blocks"],
        json!([{"table": {
            "columnCount": 2,
            "rows": [
                [{"markup": {"text": "A"}, "isHeader": true}],
                [
                    {
                        "markup": {"text": "1", "runs": [{"start": 0, "end": 1, "bold": true}]},
                        "align": "right",
                    },
                    {"markup": {"text": "2"}},
                ],
            ],
        }}])
    );
}

#[test]
fn a_table_without_cells_is_shown_as_its_text() {
    assert_eq!(
        document("<table><caption>only</caption></table><details>more</details>")["blocks"][0],
        json!({"text": {"text": "only"}})
    );
}

#[test]
fn details_have_their_first_summary_apart_from_their_body() {
    let document = document(
        "<details><div><summary>More <b>info</b></summary></div><p>hidden</p>\
         <details>inner</details></details>",
    );
    let details = &document["blocks"][0]["details"];

    assert_eq!(
        details["summary"],
        json!({"text": "More info", "runs": [{"start": 5, "end": 9, "bold": true}]})
    );
    assert_eq!(details["body"][0], json!({"text": {"text": "hidden"}}));
    assert_eq!(
        details["body"][1]["details"]["body"],
        json!([{"text": {"text": "inner"}}])
    );
    assert!(details["body"][1]["details"].get("summary").is_none());
}

#[test]
fn details_are_told_apart_by_their_content_and_then_by_their_order() {
    let document = document(
        "<details><summary>a</summary>x</details><details><summary>a</summary>x</details>\
         <details><summary>b</summary>x</details>",
    );
    let identity = |index: usize| {
        document["blocks"][index]["details"]["identity"]
            .as_str()
            .map(str::to_owned)
    };
    let (Some(first), Some(second), Some(other)) = (identity(0), identity(1), identity(2)) else {
        panic!("every details has an identity: {document}");
    };

    assert_eq!(first.split(':').next(), second.split(':').next());
    assert!(
        first.ends_with(":0") && second.ends_with(":1"),
        "{first} {second}"
    );
    assert_ne!(first.split(':').next(), other.split(':').next());
    assert!(other.ends_with(":0"), "{other}");
}

#[test]
fn elements_that_hold_no_message_text_are_left_out() {
    assert_eq!(
        paragraph("a<mx-reply><blockquote>fallback</blockquote></mx-reply><script>x</script>b"),
        json!({"text": "ab"})
    );
}

#[test]
fn html_over_the_budget_has_no_document() {
    assert_eq!(
        document_of_shown_html(&"<b>".repeat(html_budget::MAX_DEPTH + 1)),
        None
    );
    assert_eq!(
        document_of_shown_html(&"a".repeat(html_budget::MAX_BYTES + 1)),
        None
    );
}

#[test]
fn html_as_deep_as_the_budget_allows_has_a_document() {
    let quotes = html_budget::MAX_DEPTH;
    let html = format!(
        "{}x{}",
        "<blockquote>".repeat(quotes),
        "</blockquote>".repeat(quotes)
    );

    let mut blocks = &document_of_shown_html(&html)
        .unwrap_or_else(|| panic!("within the budget"))
        .blocks;
    let mut depth = 0;
    while let [MessageBlockData::Quote(quote)] = blocks.as_slice() {
        blocks = quote;
        depth += 1;
    }

    assert_eq!(depth, quotes);
}

#[test]
fn the_nodes_of_html_are_its_text_and_its_elements_with_their_attributes() {
    let contents = contents_of_html(
        "a<!-- gone --><a href=\"https://example.org\" title=\"t\"><b>c</b></a><br>",
    );

    assert_eq!(
        json!(contents)["nodes"],
        json!([
            "a",
            {
                "name": "a",
                "attributes": {"href": "https://example.org", "title": "t"},
                "children": [{"name": "b", "children": ["c"]}],
            },
            {"name": "br"},
        ])
    );
}

#[test]
fn html_over_the_budget_has_no_nodes() {
    assert_eq!(
        contents_of_html(&"<b>".repeat(html_budget::MAX_DEPTH + 1)),
        None
    );
}

#[test]
fn a_run_is_three_numbers_and_shares_its_formatting_with_the_runs_like_it() {
    assert_eq!(
        encoded("<b>a</b> <i>b</i> <b>c</b>"),
        json!({
            "blocks": [{"text": {"text": "a b c", "runs": [[0, 1, 0], [2, 3, 1], [4, 5, 0]]}}],
            "styles": [{"bold": true}, {"italic": true}],
        })
    );
}

#[test]
fn the_runs_of_every_block_share_the_formatting_of_the_document() {
    let document = encoded("<b>a</b><table><tr><td><b>b</b></td></tr></table>");

    assert_eq!(document["styles"], json!([{"bold": true}]));
    assert_eq!(document["blocks"][0]["text"]["runs"], json!([[0, 1, 0]]));
    assert_eq!(
        document["blocks"][1]["table"]["rows"][0][0]["markup"]["runs"],
        json!([[0, 1, 0]])
    );
}

#[test]
fn an_anchor_points_at_its_href_and_at_the_anchor_around_it() {
    let url = "https://example.org";
    let document = encoded(&format!(
        "<a href=\"{url}\">a<table><tr><td><a>b</a><a href=\"{url}\">c</a></td></tr></table></a>"
    ));

    assert_eq!(document["strings"], json!([url]));
    assert_eq!(
        document["anchors"],
        json!([{"href": 0}, {"outer": 0}, {"href": 0, "outer": 0}])
    );
    assert_eq!(
        document["styles"],
        json!([{"anchor": 0}, {"anchor": 1}, {"anchor": 2}])
    );
}

#[test]
fn a_document_without_formatting_has_no_tables() {
    assert_eq!(
        encoded("plain"),
        json!({"blocks": [{"text": {"text": "plain"}}]})
    );
}

#[test]
fn the_images_of_html_are_the_ones_its_document_shows() {
    let contents = contents_of_html(
        "<img src=\"mxc://example.org/a\" alt=\":wave:\">\
         <img src=\"https://example.org/a.png\" alt=\":remote:\">\
         <mx-reply><img src=\"mxc://example.org/quoted\" alt=\":quoted:\"></mx-reply>\
         <details><summary><img src=\"mxc://example.org/b\" title=\"plain\"></summary>\
         <b><img data-mx-emoticon src=\"mxc://example.org/c\"></b></details>",
    );

    assert_eq!(
        json!(contents)["images"],
        json!([
            {"url": "mxc://example.org/a", "alt": ":wave:", "isEmoticon": true},
            {"url": "mxc://example.org/b", "alt": "plain"},
            {"url": "mxc://example.org/c", "alt": "", "isEmoticon": true},
        ])
    );
}

/// The document of the emote `html` with `sender` written where there is
/// room for it, the way Dart writes it: over the placeholder, with one
/// space where the sender ends in one and the text it joins starts with
/// one, and with everything behind it moved by what that takes more.
fn emote(html: &str, sender: &str) -> Value {
    let Some(emote) = emote_document_of_shown_html(html) else {
        panic!("{html} has no document as an emote");
    };
    let mut document = json!(emote.document);
    let markup = &mut document["blocks"][0]["text"];
    let own = markup["text"].as_str().unwrap_or_default().to_owned();
    let Some(own) = own.strip_prefix(SENDER_PLACEHOLDER) else {
        panic!("{own} starts with the placeholder");
    };
    let sender = match sender.strip_suffix(' ') {
        Some(without_space) if emote.joins_text && own.starts_with(' ') => without_space,
        _ => sender,
    };
    markup["text"] = json!(format!("{sender}{own}"));
    let moved_by = sender.encode_utf16().count() as u64 - 1;
    let moved = |offset: &mut Value| {
        let at = offset.as_u64().unwrap_or_default();
        *offset = json!(if at == 0 { 0 } else { at + moved_by });
    };
    let Some(fields) = markup.as_object_mut() else {
        panic!("the first block is text");
    };
    for (name, field) in fields.iter_mut() {
        for item in field.as_array_mut().into_iter().flatten() {
            match name.as_str() {
                "runs" => {
                    moved(&mut item[0]);
                    moved(&mut item[1]);
                }
                "rules" => moved(item),
                "images" => moved(&mut item["offset"]),
                _ => {
                    moved(&mut item["start"]);
                    moved(&mut item["end"]);
                }
            }
        }
    }
    document
}

/// The document of HTML with the sender written into it, as it was read
/// before an emote came with a document of its own.
fn emote_as_html(html: &str, sender: &str) -> Value {
    let at = end_of_opening_paragraph(html).unwrap_or(0);
    encoded(&format!("{}{sender}{}", &html[..at], &html[at..]))
}

const EMOTES: [&str; 37] = [
    "<p><b>waves</b> at <a href=\"https://example.org/page\">a page</a></p>",
    "waves",
    " waves",
    "<b>waves</b>",
    "<b> waves</b>",
    "<span> waves</span>",
    "<p>waves</p><p>again</p>",
    "<p> waves</p>",
    " \n<p><i> waves</i> back</p>",
    "<p class=\"a\">waves</p>",
    "<p></p>",
    "<p> </p>after",
    "",
    " ",
    "<pre>code</pre>",
    "<pre><code class=\"language-rust\">let a;</code></pre>after",
    "<blockquote>quoted</blockquote>",
    "<blockquote>quoted</blockquote> and <b>more</b>",
    "<p><blockquote>quoted</blockquote></p>",
    "<ul><li>a</li></ul>",
    "<b><ol start=\"3\"><li>a</li><li>b</li></ol></b>",
    "<h1>title</h1>",
    "<hr>",
    "<hr>a<hr>",
    "<br>waves",
    "<table><tr><td>cell</td></tr></table>",
    "<details><summary>s</summary>b</details>",
    "<img src=\"mxc://a/b\" alt=\":a:\">",
    "<img src=\"mxc://a/b\" alt=\":a:\"> <img src=\"https://a/b\" alt=\"b\">",
    "<span data-mx-spoiler=\"why\">hidden <img src=\"mxc://a/b\"></span>",
    "<para>waves</para>",
    "<pre> kept</pre>",
    "&nbsp;waves",
    "x<sup>2</sup> + <sub>i</sub>",
    "<a href=\"https://example.org\">a <a href=\"https://matrix.to/#/@a:b.c\">b</a></a>",
    "😀 <b>𝒳</b>",
    "<p>one</p><table><tr><th>h</th></tr></table><blockquote><blockquote>q</blockquote></blockquote>",
];

#[test]
fn the_sender_of_an_emote_reads_as_if_it_had_been_in_the_html() {
    for sender in ["* Alice ", "* A lice", "*", "* 😀 "] {
        for html in EMOTES {
            assert_eq!(
                emote(html, sender),
                emote_as_html(html, sender),
                "{html:?} of {sender:?}"
            );
        }
    }
}

/// Tag soup with text and white space between the tags, the same for every
/// run, as the sanitizer leaves it.
fn shown_tag_soup(seed: u64) -> String {
    const PIECES: [&str; 24] = [
        "<b>",
        "</b>",
        "<i>",
        "<a href=\"https://example.org\">",
        "</a>",
        "<p>",
        "</p>",
        "<div>",
        "<blockquote>",
        "</blockquote>",
        "<ul><li>",
        "<pre>",
        "</pre>",
        "<table><tr><td>",
        "</table>",
        "<details><summary>",
        "</details>",
        "<span data-mx-spoiler=\"r\">",
        "</span>",
        "<br>",
        "<hr>",
        "<img src=\"mxc://a/b\">",
        " ",
        "x",
    ];
    let mut state = seed;
    let mut soup = String::new();
    for _ in 0..(4 + seed % 12) {
        state = state
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        soup.push_str(PIECES[(state >> 33) as usize % PIECES.len()]);
    }
    match crate::html::sanitized_message_html(&soup, ruma::html::RemoveReplyFallback::No) {
        Some(shown) => shown,
        None => panic!("{soup} is within the budget"),
    }
}

#[test]
fn the_sender_of_an_emote_reads_as_if_it_had_been_in_any_html() {
    for seed in 0..4_000 {
        let html = shown_tag_soup(seed);

        assert_eq!(
            emote(&html, "* Alice "),
            emote_as_html(&html, "* Alice "),
            "{html:?}"
        );
    }
}

#[test]
fn what_lies_behind_the_sender_of_an_emote_moves_by_what_is_written_for_it() {
    let emote = emote_document_of_shown_html("<p>waves <b>back</b></p>");

    assert_eq!(
        json!(emote),
        json!({
            "document": {
                "blocks": [{"text": {"text": "\u{fffc}waves back", "runs": [[7, 11, 0]]}}],
                "styles": [{"bold": true}],
            },
            "joinsText": true,
        })
    );
}

#[test]
fn the_sender_of_an_emote_joins_only_text_that_follows_it_directly() {
    let joins = |html: &str| emote_document_of_shown_html(html).map(|emote| emote.joins_text);

    assert_eq!(joins("waves"), Some(true));
    assert_eq!(joins("<p> waves</p>"), Some(true));
    assert_eq!(joins("<b> waves</b>"), Some(false));
    assert_eq!(joins("<p><i>waves</i></p>"), Some(false));
    assert_eq!(joins(""), Some(false));
}

#[test]
fn an_emote_over_the_budget_has_no_document() {
    assert_eq!(
        emote_document_of_shown_html(&"<b>".repeat(html_budget::MAX_DEPTH + 1)),
        None
    );
}

#[test]
fn the_opening_paragraph_ends_where_dart_finds_its_end() {
    assert_eq!(end_of_opening_paragraph("<p>a"), Some(3));
    assert_eq!(end_of_opening_paragraph(" \n\u{a0}<p>a"), Some(7));
    assert_eq!(end_of_opening_paragraph("<p class=\"a\">b"), Some(13));
    assert_eq!(end_of_opening_paragraph("<p\n>b"), Some(4));
    assert_eq!(end_of_opening_paragraph("<pre>a</pre>"), None);
    assert_eq!(end_of_opening_paragraph("<p"), None);
    assert_eq!(end_of_opening_paragraph("<p a"), None);
    assert_eq!(end_of_opening_paragraph("a<p>b"), None);
    assert_eq!(end_of_opening_paragraph(""), None);
}

/// Emotes with the documents Rust reads them into, for the tests of Dart,
/// which has no way to ask for them: there they must lay out, with the
/// sender written in, like HTML read with the sender in it.
const EMOTE_DOCUMENTS: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../test/pages/chat_room/emote_documents.json"
);

/// `UPDATE_EMOTE_DOCUMENTS=1` writes the file anew.
#[test]
fn the_emote_documents_the_tests_of_dart_lay_out_are_the_ones_read_here() {
    let emotes: Vec<Value> = EMOTES
        .iter()
        .map(|html| (*html).to_owned())
        .chain((0..200).map(shown_tag_soup))
        .map(|html| json!({"emote": emote_document_of_shown_html(&html), "html": html}))
        .collect();
    let lines: Vec<String> = emotes.iter().map(Value::to_string).collect();
    let read = format!("[\n{}\n]\n", lines.join(",\n"));

    if std::env::var_os("UPDATE_EMOTE_DOCUMENTS").is_some()
        && let Err(error) = std::fs::write(EMOTE_DOCUMENTS, &read)
    {
        panic!("{EMOTE_DOCUMENTS} cannot be written: {error}");
    }
    let kept = std::fs::read_to_string(EMOTE_DOCUMENTS).unwrap_or_default();

    assert!(
        kept == read,
        "{EMOTE_DOCUMENTS} is not what is read now; UPDATE_EMOTE_DOCUMENTS=1 writes it"
    );
}
