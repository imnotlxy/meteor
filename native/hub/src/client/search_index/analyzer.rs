//! Splits text into search terms by writing system rather than by language.
//!
//! A chat room mixes languages and a message is too short to detect its
//! language, so nothing here depends on one and there is no dictionary.
//! Words come from the rules of UAX #29. Scripts that do not put spaces between
//! words, and Hangul, whose particles attach to the word before them, are
//! indexed as every character and every pair of neighbouring characters: a
//! query of several characters is then a phrase of pairs, so that "天气很好"
//! needs 天气, 气很 and 很好 in a row.
//!
//! The known cost is that a pair can span two real words: 京都 also finds
//! 東京都. A chat search must above all not miss a message, and its results are
//! ordered by time, not relevance.

use tantivy::tokenizer::{Token, TokenStream, Tokenizer};
use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};
use unicode_segmentation::UnicodeSegmentation;

/// What tantivy's own tokenizers drop as well: nobody searches for a term this
/// long, and it is usually an encoded blob.
const MAX_TERM_BYTES: usize = 255;

/// The terms a query has to find: all groups, each a term or a phrase of
/// adjacent terms. Empty for a query of only symbols, which the index cannot
/// answer.
pub(in crate::client) fn query_groups(query: &str) -> Vec<Vec<String>> {
    pieces(&normalize(query))
        .into_iter()
        .map(|piece| match piece {
            Piece::Word(parts) => parts,
            Piece::Run(characters) if characters.len() == 1 => {
                vec![characters.iter().collect()]
            }
            Piece::Run(characters) => characters
                .windows(2)
                .map(|pair| pair.iter().collect())
                .collect(),
        })
        .collect()
}

fn index_terms(text: &str) -> Vec<(String, usize)> {
    let mut terms = Vec::new();
    let mut position = 0;
    for piece in pieces(&normalize(text)) {
        match piece {
            Piece::Word(parts) => {
                for part in parts {
                    terms.push((part, position));
                    position += 1;
                }
            }
            Piece::Run(characters) => {
                for (index, character) in characters.iter().enumerate() {
                    terms.push((character.to_string(), position));
                    if let Some(next) = characters.get(index + 1) {
                        terms.push(([*character, *next].iter().collect(), position));
                    }
                    position += 1;
                }
            }
        }
    }
    terms
}

/// Width variants, case and optional marks must not decide whether a message
/// is found. Only the scripts whose marks readers leave out lose them: Japanese
/// voicing marks and Thai vowels tell words apart.
fn normalize(text: &str) -> String {
    let lowercase = text.nfkc().collect::<String>().to_lowercase();
    let mut folded = String::with_capacity(lowercase.len());
    let mut base_has_optional_marks = false;
    for character in lowercase.nfd() {
        if is_combining_mark(character) {
            if base_has_optional_marks {
                continue;
            }
        } else {
            base_has_optional_marks = has_optional_marks(character);
        }
        match character {
            'ß' => folded.push_str("ss"),
            'ς' => folded.push('σ'),
            _ => folded.push(character),
        }
    }
    folded.nfc().collect()
}

fn has_optional_marks(character: char) -> bool {
    matches!(
        character,
        'a'..='z'
            | '\u{00C0}'..='\u{024F}'
            | '\u{0370}'..='\u{052F}'
            | '\u{0590}'..='\u{06FF}'
            | '\u{0750}'..='\u{077F}'
            | '\u{1E00}'..='\u{1FFF}'
    )
}

/// Han, kana, Hangul and the scripts of South East Asia written without
/// spaces, with the marks that only occur inside their words.
fn is_unspaced(character: char) -> bool {
    matches!(
        character,
        '\u{0E00}'..='\u{0EFF}'
            | '\u{1000}'..='\u{109F}'
            | '\u{1100}'..='\u{11FF}'
            | '\u{1780}'..='\u{17FF}'
            | '\u{19E0}'..='\u{19FF}'
            | '\u{3005}'..='\u{3007}'
            | '\u{3021}'..='\u{3029}'
            | '\u{3038}'..='\u{303B}'
            | '\u{3041}'..='\u{309F}'
            | '\u{30A1}'..='\u{30FF}'
            | '\u{3130}'..='\u{318F}'
            | '\u{31F0}'..='\u{31FF}'
            | '\u{3400}'..='\u{4DBF}'
            | '\u{4E00}'..='\u{9FFF}'
            | '\u{A960}'..='\u{A97F}'
            | '\u{A9E0}'..='\u{A9FF}'
            | '\u{AA60}'..='\u{AA7F}'
            | '\u{AC00}'..='\u{D7FF}'
            | '\u{F900}'..='\u{FAFF}'
            | '\u{1B000}'..='\u{1B16F}'
            | '\u{20000}'..='\u{323AF}'
    )
}

#[derive(Debug, PartialEq)]
enum Piece {
    /// One word of a spaced script. Its parts are what its punctuation
    /// separates, so that "report" finds report.pdf.
    Word(Vec<String>),
    /// Unbroken text of the unspaced scripts.
    Run(Vec<char>),
}

/// Expects normalized text.
fn pieces(text: &str) -> Vec<Piece> {
    let mut pieces = Vec::new();
    let mut run = Vec::new();
    let mut run_end = 0;
    for (start, word) in text.unicode_word_indices() {
        if start != run_end {
            end_run(&mut run, &mut pieces);
        }
        let mut parts = Vec::new();
        let mut part = String::new();
        let mut in_unspaced = false;
        for character in word.chars() {
            if is_unspaced(character) || (in_unspaced && is_combining_mark(character)) {
                end_part(&mut part, &mut parts);
                end_word(&mut parts, &mut pieces, &mut run);
                run.push(character);
                in_unspaced = true;
                continue;
            }
            in_unspaced = false;
            if character.is_alphanumeric() || is_combining_mark(character) {
                end_run(&mut run, &mut pieces);
                part.push(character);
            } else {
                end_part(&mut part, &mut parts);
            }
        }
        end_part(&mut part, &mut parts);
        end_word(&mut parts, &mut pieces, &mut run);
        run_end = start + word.len();
    }
    end_run(&mut run, &mut pieces);
    pieces
}

fn end_part(part: &mut String, parts: &mut Vec<String>) {
    if !part.is_empty() {
        let part = std::mem::take(part);
        if part.len() <= MAX_TERM_BYTES {
            parts.push(part);
        }
    }
}

fn end_word(parts: &mut Vec<String>, pieces: &mut Vec<Piece>, run: &mut Vec<char>) {
    if !parts.is_empty() {
        end_run(run, pieces);
        pieces.push(Piece::Word(std::mem::take(parts)));
    }
}

fn end_run(run: &mut Vec<char>, pieces: &mut Vec<Piece>) {
    if !run.is_empty() {
        pieces.push(Piece::Run(std::mem::take(run)));
    }
}

/// [`index_terms`] for tantivy. Queries skip it, see [`query_groups`].
#[derive(Clone, Default)]
pub(super) struct MessageTokenizer;

pub(super) struct MessageTokenStream {
    tokens: std::vec::IntoIter<Token>,
    current: Token,
}

impl Tokenizer for MessageTokenizer {
    type TokenStream<'a> = MessageTokenStream;

    fn token_stream<'a>(&'a mut self, text: &'a str) -> Self::TokenStream<'a> {
        let tokens: Vec<Token> = index_terms(text)
            .into_iter()
            .map(|(term, position)| Token {
                text: term,
                position,
                ..Token::default()
            })
            .collect();
        MessageTokenStream {
            tokens: tokens.into_iter(),
            current: Token::default(),
        }
    }
}

impl TokenStream for MessageTokenStream {
    fn advance(&mut self) -> bool {
        match self.tokens.next() {
            Some(token) => {
                self.current = token;
                true
            }
            None => false,
        }
    }

    fn token(&self) -> &Token {
        &self.current
    }

    fn token_mut(&mut self) -> &mut Token {
        &mut self.current
    }
}

#[cfg(test)]
mod tests {
    use super::{index_terms, query_groups};

    /// Whether the query's phrases all occur in the text, the way the index
    /// decides it.
    fn finds(text: &str, query: &str) -> bool {
        let terms = index_terms(text);
        let groups = query_groups(query);
        !groups.is_empty()
            && groups.iter().all(|group| {
                terms.iter().any(|(_, start)| {
                    group.iter().enumerate().all(|(offset, term)| {
                        terms
                            .iter()
                            .any(|(found, at)| found == term && *at == start + offset)
                    })
                })
            })
    }

    #[test]
    fn finds_chinese_words_without_spaces() {
        assert!(finds("今天天气很好", "天气"));
        assert!(finds("今天天气很好", "天气很好"));
        assert!(!finds("今天天气很好", "天好"));
        assert!(!finds("今天天气很好", "气好很"));
    }

    #[test]
    fn a_single_character_finds_any_message_with_it() {
        assert!(finds("今天天气很好", "气"));
        assert!(finds("今天天气很好", "好"));
        assert!(finds("สวัสดี", "ส"));
        assert!(finds("서울에서", "서"));
    }

    #[test]
    fn query_of_several_characters_is_a_phrase_of_pairs() {
        assert_eq!(query_groups("天气很好"), vec![vec!["天气", "气很", "很好"]]);
        assert_eq!(query_groups("天"), vec![vec!["天"]]);
    }

    #[test]
    fn finds_japanese_mixing_kanji_and_kana() {
        let text = "東京に行きました、コーヒーを飲む";
        assert!(finds(text, "東京"));
        assert!(finds(text, "行きました"));
        assert!(finds(text, "に行き"));
        assert!(finds(text, "コーヒー"));
        assert!(finds(text, "ヒー"));
    }

    #[test]
    fn japanese_voicing_marks_tell_words_apart() {
        assert!(!finds("かき", "がき"));
        assert!(finds("がき", "がき"));
    }

    #[test]
    fn finds_korean_words_with_particles_attached() {
        assert!(finds("서울에서 만나요", "서울"));
        assert!(finds("서울에서 만나요", "만나"));
        assert!(!finds("서울에서 만나요", "울만"));
    }

    #[test]
    fn finds_thai_words_without_spaces() {
        assert!(finds("ผมกินข้าวที่บ้าน", "กินข้าว"));
        assert!(finds("ผมกินข้าวที่บ้าน", "บ้าน"));
        assert!(!finds("ผมกินข้าวที่บ้าน", "ข้าวกิน"));
    }

    #[test]
    fn latin_ignores_case_and_diacritics() {
        assert!(finds("Café crème", "cafe"));
        assert!(finds("cafe creme", "CAFÉ"));
        assert!(finds("Straße", "strasse"));
        assert!(finds("ΣΟΦΟΣ", "σοφος"));
    }

    #[test]
    fn full_and_half_width_forms_are_the_same() {
        assert!(finds("ＭＡＴＲＩＸ １２３", "matrix 123"));
        assert!(finds("ｺｰﾋｰ", "コーヒー"));
        assert!(finds("コーヒー", "ｺｰﾋｰ"));
    }

    #[test]
    fn finds_every_script_of_a_mixed_sentence() {
        let text = "Meteor支持Matrix协议、東京タワー와 서울, Привет!";
        for query in ["meteor", "支持", "matrix协议", "タワー", "서울", "привет"] {
            assert!(finds(text, query), "{query}");
        }
    }

    #[test]
    fn several_words_all_have_to_be_there_in_any_order() {
        assert!(finds("the quick brown fox", "fox quick"));
        assert!(!finds("the quick brown fox", "fox slow"));
    }

    #[test]
    fn finds_parts_of_file_names() {
        assert!(finds("quarterly_report.final.pdf", "report"));
        assert!(finds("quarterly_report.final.pdf", "pdf"));
        assert!(finds("quarterly_report.final.pdf", "report.final"));
        assert!(!finds("quarterly_report.final.pdf", "final.report"));
    }

    #[test]
    fn a_pair_can_span_two_real_words() {
        // 東京都 is 東京 + 都, and 京都 is another city: the known cost of
        // having no dictionary.
        assert!(finds("東京都に住む", "京都"));
    }

    #[test]
    fn symbols_alone_are_no_query() {
        assert!(query_groups("!!! ...").is_empty());
        assert!(query_groups("🎉").is_empty());
    }

    #[test]
    fn terms_too_long_to_be_words_are_dropped() {
        let blob = "a".repeat(300);
        assert!(
            index_terms(&format!("{blob} word"))
                .iter()
                .all(|(term, _)| term == "word")
        );
    }
}
