//! Tells whether two Dart sources are the same code, without Dart: the
//! check of the committed files runs where there is none.
//!
//! `dart format` moves white space between tokens and adds or drops the
//! comma before a closing bracket, and nothing else. So the sources are cut
//! into tokens, a string or a comment being one whatever is in it, and are
//! the same if their tokens are, but for those commas.

/// A piece of Dart that is one thing to the language.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Token<'a> {
    /// A name, a keyword or a number.
    Word(&'a str),
    /// A string as it is written, quotes and all.
    Text(&'a str),
    Comment(&'a str),
    Sign(&'a str),
}

/// The signs of more than one letter, the longest first.
const SIGNS: &[&str] = &[
    ">>>=", "...?", "<<=", ">>=", ">>>", "??=", "~/=", "?..", "...", "==", "!=", "<=", ">=", "&&",
    "||", "??", "?.", "..", "=>", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<",
    ">>", "~/",
];

/// The words a parenthesis after which is an expression of its own rather
/// than the arguments of a call.
const BEFORE_AN_EXPRESSION: &[&str] = &[
    "return", "await", "yield", "in", "case", "is", "as", "throw", "else", "when", "do", "const",
];

fn is_word(letter: char) -> bool {
    letter.is_alphanumeric() || letter == '_' || letter == '$'
}

/// Where the string that starts at the quote at `from` ends. An
/// interpolation may hold strings of its own, quotes and all.
fn string_end(source: &str, from: usize, raw: bool) -> usize {
    let rest = &source[from..];
    let quote = if rest.starts_with('"') { '"' } else { '\'' };
    let triple = quote.to_string().repeat(3);
    let closing = if rest.starts_with(&triple) {
        triple.as_str()
    } else {
        &triple[..1]
    };
    let mut at = from + closing.len();
    while at < source.len() {
        let rest = &source[at..];
        if rest.starts_with(closing) {
            return at + closing.len();
        }
        if !raw && rest.starts_with('\\') {
            at += 1 + rest[1..].chars().next().map_or(0, char::len_utf8);
        } else if !raw && rest.starts_with("${") {
            at = interpolation_end(source, at + 2);
        } else {
            at += rest.chars().next().map_or(1, char::len_utf8);
        }
    }
    source.len()
}

/// Where the `${` whose inside starts at `from` ends.
fn interpolation_end(source: &str, from: usize) -> usize {
    let mut depth = 1;
    let mut at = from;
    while at < source.len() {
        let rest = &source[at..];
        let next = rest.chars().next().map_or(1, char::len_utf8);
        if rest.starts_with(['\'', '"']) {
            at = string_end(source, at, false);
            continue;
        }
        if rest.starts_with('{') {
            depth += 1;
        } else if rest.starts_with('}') {
            depth -= 1;
            if depth == 0 {
                return at + 1;
            }
        }
        at += next;
    }
    source.len()
}

/// Where the block comment that starts at `from` ends; they nest.
fn block_comment_end(source: &str, from: usize) -> usize {
    let mut depth = 0;
    let mut at = from;
    while at < source.len() {
        let rest = &source[at..];
        if rest.starts_with("/*") {
            depth += 1;
            at += 2;
        } else if rest.starts_with("*/") {
            depth -= 1;
            at += 2;
            if depth == 0 {
                return at;
            }
        } else {
            at += rest.chars().next().map_or(1, char::len_utf8);
        }
    }
    source.len()
}

fn tokens(source: &str) -> Vec<Token<'_>> {
    let mut tokens = Vec::new();
    let mut at = 0;
    while at < source.len() {
        let rest = &source[at..];
        let Some(letter) = rest.chars().next() else {
            break;
        };
        if letter.is_whitespace() {
            at += letter.len_utf8();
        } else if rest.starts_with("//") {
            let end = rest.find('\n').map_or(source.len(), |line| at + line);
            tokens.push(Token::Comment(source[at..end].trim_end()));
            at = end;
        } else if rest.starts_with("/*") {
            let end = block_comment_end(source, at);
            tokens.push(Token::Comment(&source[at..end]));
            at = end;
        } else if letter == '\'' || letter == '"' {
            let end = string_end(source, at, false);
            tokens.push(Token::Text(&source[at..end]));
            at = end;
        } else if letter == 'r' && rest[1..].starts_with(['\'', '"']) {
            let end = string_end(source, at + 1, true);
            tokens.push(Token::Text(&source[at..end]));
            at = end;
        } else if is_word(letter) {
            let word_end = |from: usize| {
                let after = &rest[from..];
                from + after.find(|letter| !is_word(letter)).unwrap_or(after.len())
            };
            let mut length = word_end(0);
            let fraction = rest[length..].strip_prefix('.');
            let has_fraction = fraction
                .is_some_and(|digits| digits.starts_with(|digit: char| digit.is_ascii_digit()));
            if letter.is_ascii_digit() && has_fraction {
                length = word_end(length + 1);
            }
            tokens.push(Token::Word(&rest[..length]));
            at += length;
        } else {
            let sign = SIGNS.iter().find(|sign| rest.starts_with(**sign));
            let length = sign.map_or(letter.len_utf8(), |sign| sign.len());
            tokens.push(Token::Sign(&rest[..length]));
            at += length;
        }
    }
    tokens
}

/// Whether the `<` that the `>` at `close` ends comes after a name, with
/// nothing but types between the two: then they hold type arguments, and
/// what follows them in parentheses is arguments.
fn closes_type_arguments(tokens: &[Token<'_>], close: usize) -> bool {
    let mut depth = 0;
    for at in (0..=close).rev() {
        match tokens[at] {
            Token::Sign(">") => depth += 1,
            Token::Sign(">>") => depth += 2,
            Token::Sign("<") => {
                depth -= 1;
                if depth == 0 {
                    return at > 0 && matches!(tokens[at - 1], Token::Word(_));
                }
            }
            Token::Word(_) | Token::Sign("," | "?" | "." | "(" | ")") => {}
            _ => return false,
        }
    }
    false
}

/// Whether the `(` at `open` starts the arguments of a call or the
/// parameters of a declaration, where a comma before the `)` says nothing.
/// Anywhere else `(a,)` is a record of one field and `(a)` is `a`.
fn opens_arguments(tokens: &[Token<'_>], open: usize) -> bool {
    let Some(before) = open.checked_sub(1) else {
        return false;
    };
    match tokens[before] {
        Token::Word(word) => !BEFORE_AN_EXPRESSION.contains(&word),
        Token::Sign(")" | "]" | "!") => true,
        Token::Sign(">" | ">>") => closes_type_arguments(tokens, before),
        _ => false,
    }
}

/// The tokens without the commas that say nothing: those before a `]` or a
/// `}`, and those before the `)` of arguments or parameters.
fn without_optional_commas<'a>(tokens: &[Token<'a>]) -> Vec<Token<'a>> {
    let mut kept = Vec::with_capacity(tokens.len());
    let mut open_arguments = Vec::new();
    for (at, token) in tokens.iter().enumerate() {
        let optional = match (token, tokens.get(at + 1)) {
            (Token::Sign(","), Some(Token::Sign("]" | "}"))) => true,
            (Token::Sign(","), Some(Token::Sign(")"))) => {
                open_arguments.last().copied().unwrap_or(false)
            }
            _ => false,
        };
        match token {
            Token::Sign("(") => open_arguments.push(opens_arguments(tokens, at)),
            Token::Sign(")") => {
                open_arguments.pop();
            }
            _ => {}
        }
        if !optional {
            kept.push(token.clone());
        }
    }
    kept
}

/// Whether two Dart sources are the same code however `dart format` laid
/// them out.
pub fn same_code(one: &str, other: &str) -> bool {
    without_optional_commas(&tokens(one)) == without_optional_commas(&tokens(other))
}

/// What the strings written out in the source hold, for those that are a
/// text alone: one with an interpolation is not a name anything is known by.
pub fn string_literals(source: &str) -> Vec<&str> {
    let texts = tokens(source).into_iter().filter_map(|token| match token {
        Token::Text(text) => Some(text.strip_prefix('r').unwrap_or(text)),
        _ => None,
    });
    texts
        .filter(|text| !text.contains('$'))
        .map(|text| text.trim_matches(['\'', '"']))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::{Token, same_code, string_literals, tokens};

    #[test]
    fn the_strings_of_a_source_are_found_however_they_are_quoted() {
        let source = "f('a_b', \"c\", r'd', 'e $f'); // 'g'\nconst h = \'\'\'i\'\'\';";
        assert_eq!(string_literals(source), ["a_b", "c", "d", "i"]);
    }

    #[test]
    fn layout_between_tokens_is_no_difference() {
        let written =
            "f(a, b, {c: 1, }); [x, ] Future<void> g({required int a, }) => h('k', {'a': a, }, );";
        let formatted = "f(\n  a,\n  b,\n  {c: 1},\n);\n[x]\nFuture<void> g({required int a}) =>\n    h('k', {'a': a});";
        assert!(same_code(written, formatted));
        assert!(same_code("enum E { a, b; }", "enum E {\n  a,\n  b;\n}"));
        assert!(same_code(
            "switch (n) {'a' => a, _ => b, }",
            "switch (n) {\n  'a' => a,\n  _ => b\n}"
        ));
        assert!(same_code(
            "_on<List<int>>('e', (p) => p, )",
            "_on<List<int>>('e', (p) => p)"
        ));
    }

    #[test]
    fn a_key_with_a_space_in_it_is_another_key() {
        assert!(!same_code("{'roomId': roomId}", "{'room Id': roomId}"));
        assert!(!same_code("{'roomId': roomId}", "{'room\nId': roomId}"));
        assert!(!same_code("{'roomId': roomId}", "{' roomId': roomId}"));
    }

    #[test]
    fn what_is_in_a_string_or_a_comment_is_compared_as_it_is() {
        assert!(!same_code("f('a,)')", "f('a)')"));
        assert!(!same_code("f('a, ]')", "f('a]')"));
        assert!(!same_code("/// a, b\nint x;", "/// a,b\nint x;"));
        assert!(!same_code("/// one two\nint x;", "/// onetwo\nint x;"));
        assert!(!same_code("// ignore: a\nint x;", "// ignore: b\nint x;"));
        assert!(!same_code("/// a\n/// b\nint x;", "/// a b\nint x;"));
        assert!(!same_code("int x;", "// int x;"));
        assert!(!same_code("'a $b'", "'a  $b'"));
        assert!(same_code("  /// a\n  int x;", "/// a  \nint x;"));
    }

    #[test]
    fn every_token_that_means_something_is_compared() {
        let written = "Future<int?> roomCount({required String roomId, int limit = 20, }) async {\n  final result = await _run('room_count', {'roomId': roomId, 'limit': limit, });\n  return result.value as int?;\n}";
        let changed = [
            ("'roomId'", "'roomID'"),
            ("'room_count'", "'room_counts'"),
            ("int?>", "int>"),
            ("String roomId", "String? roomId"),
            ("limit = 20", "limit = 21"),
            ("roomCount(", "roomsCount("),
            ("required ", ""),
            ("as int?", "as int"),
            ("await ", ""),
            ("'limit': limit", "'limit': limit + 1"),
            (
                "{'roomId': roomId, 'limit': limit, }",
                "{'limit': limit, 'roomId': roomId, }",
            ),
        ];
        for (from, to) in changed {
            assert!(written.contains(from), "{from}");
            assert!(
                !same_code(written, &written.replace(from, to)),
                "{from} -> {to}"
            );
        }
        let laid_out = written
            .replace(", }", "}")
            .replace("  ", "\t")
            .replace(' ', "  ");
        assert!(same_code(written, &laid_out));
    }

    #[test]
    fn signs_are_not_put_together_or_taken_apart() {
        assert!(!same_code("a ?? b", "a ? ? b"));
        assert!(!same_code("a?.b", "a? .b"));
        assert!(!same_code("a = > b", "a => b"));
        assert!(!same_code("a - -b", "a --b"));
        assert!(!same_code("a b", "ab"));
        assert!(!same_code("1 . 5", "1.5 "));
    }

    #[test]
    fn a_comma_that_makes_a_record_is_kept() {
        assert!(!same_code("final x = (a,);", "final x = (a);"));
        assert!(!same_code("return (a,);", "return (a);"));
        assert!(!same_code("f((a,))", "f((a))"));
        assert!(!same_code("x > (a,)", "x > (a)"));
        assert!(same_code("f(a,)", "f(a)"));
        assert!(same_code("f<T>(a,)", "f<T>(a)"));
        assert!(same_code("f(a)(b,)", "f(a)(b)"));
        assert!(same_code("const Foo(this.a,);", "const Foo(this.a);"));
    }

    #[test]
    fn a_string_holds_its_quotes_and_interpolations() {
        assert_eq!(
            tokens(r#"'a \' b' "c" r'\' '${m['k']}' '''x ' y''' z"#),
            [
                Token::Text(r"'a \' b'"),
                Token::Text(r#""c""#),
                Token::Text(r"r'\'"),
                Token::Text("'${m['k']}'"),
                Token::Text("'''x ' y'''"),
                Token::Word("z"),
            ]
        );
        assert_eq!(
            tokens("a /* b /* c */ d */ e // f\ng"),
            [
                Token::Word("a"),
                Token::Comment("/* b /* c */ d */"),
                Token::Word("e"),
                Token::Comment("// f"),
                Token::Word("g"),
            ]
        );
    }
}
