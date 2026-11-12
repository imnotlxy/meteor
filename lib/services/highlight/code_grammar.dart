import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_scanner.dart';

/// One way a language quotes text.
class QuoteRule {
  const QuoteRule(
    this.open, {
    String? close,
    this.escapes = true,
    this.multiline = false,
  }) : close = close ?? open;

  final String open;
  final String close;

  /// Whether a backslash takes the next character out of the running.
  final bool escapes;
  final bool multiline;
}

/// What tells the tokens of a language with C-like lexical structure apart:
/// words, comments, quotes, numbers and names. [scanGrammar] reads code by
/// it.
class CodeGrammar {
  CodeGrammar({
    String keywords = '',
    String types = '',
    String constants = '',
    String builtins = '',
    this.ignoresCase = false,
    this.lineComments = const [],
    this.blockComments = const [],
    this.nestsBlockComments = false,
    this.commentsNeedBoundary = false,
    this.quotes = const [],
    this.quotePrefixes = const {},
    this.hasCharacterLiterals = false,
    this.hasLifetimes = false,
    this.hasHashedRawStrings = false,
    this.rawTextEscapesQuotes = false,
    this.hasPreprocessor = false,
    this.hasMacros = false,
    this.capitalizedTypes = false,
    this.keyStrings = false,
    this.sigils = const {},
    this.bracedSigils = false,
    this.hasMembers = true,
    String nameStartCharacters = '',
    String namePartCharacters = '',
  }) : keywords = _words(keywords),
       types = _words(types),
       constants = _words(constants),
       builtins = _words(builtins),
       nameStartCharacters = nameStartCharacters.codeUnits.toSet(),
       namePartCharacters = namePartCharacters.codeUnits.toSet();

  final Set<String> keywords;
  final Set<String> types;
  final Set<String> constants;

  /// Functions and commands the language comes with.
  final Set<String> builtins;

  /// Whether words are told apart whatever their case, as in SQL.
  final bool ignoresCase;

  final List<String> lineComments;
  final List<(String, String)> blockComments;
  final bool nestsBlockComments;

  /// Whether a comment only starts after whitespace, as in shells, where
  /// `$#` and `a#b` are not comments.
  final bool commentsNeedBoundary;

  /// Checked in order, so longer openings come first.
  final List<QuoteRule> quotes;

  /// The lowercase words that belong to a quote that follows them directly,
  /// like the `r` of `r"raw"`. Those with an `r` make the text raw.
  final Set<String> quotePrefixes;

  /// Whether `'a'` is a single character, which leaves other apostrophes
  /// alone.
  final bool hasCharacterLiterals;

  /// Whether an apostrophe before a name makes a lifetime, as in Rust.
  final bool hasLifetimes;

  /// Whether `r#"…"#` quotes raw text, as in Rust.
  final bool hasHashedRawStrings;

  /// Whether a backslash keeps a quote from ending raw text too, as in
  /// Python, where `r"\""` is one string. Elsewhere raw text ends at the
  /// first quote.
  final bool rawTextEscapesQuotes;

  /// Whether a line may start with a `#directive`.
  final bool hasPreprocessor;

  /// Whether `name!` calls a macro, as in Rust.
  final bool hasMacros;

  /// Whether names that start with a capital are types, and those all in
  /// capitals constants.
  final bool capitalizedTypes;

  /// Whether a quoted text before a colon is a key, as in JSON.
  final bool keyStrings;

  /// The characters that make a token of the name that follows them.
  final Map<int, CodeToken> sigils;

  /// Whether a sigil also takes a `{…}`, as the `$` of shells does.
  final bool bracedSigils;

  /// Whether a name after a `.` is a member of what is before it, which it
  /// is not where dots are part of file names.
  final bool hasMembers;

  final Set<int> nameStartCharacters;
  final Set<int> namePartCharacters;

  /// The keywords that the name of a type follows.
  static const Set<String> _typeIntroducers = {
    'class',
    'struct',
    'interface',
    'enum',
    'trait',
    'union',
    'protocol',
    'typealias',
    'mixin',
  };

  static Set<String> _words(String words) =>
      words.isEmpty ? const {} : words.split(' ').toSet();

  bool startsName(int unit) =>
      isNameStart(unit) || nameStartCharacters.contains(unit);

  bool continuesName(int unit) =>
      isNamePart(unit) ||
      nameStartCharacters.contains(unit) ||
      namePartCharacters.contains(unit);
}

/// Reads the code of [scanner] from its position to its limit by [grammar].
void scanGrammar(CodeScanner scanner, CodeGrammar grammar) {
  _GrammarLexer(scanner, grammar).run();
}

class _GrammarLexer {
  _GrammarLexer(this.scanner, this.grammar) : _start = scanner.position;

  final CodeScanner scanner;
  final CodeGrammar grammar;
  final int _start;

  /// Whether the last token was a lone `.`, which makes a member of the
  /// name after it.
  bool _afterDot = false;

  /// Whether the last token was a keyword that the name of a type follows.
  bool _afterTypeIntroducer = false;

  void run() {
    var atLineStart = true;
    while (!scanner.isDone) {
      final unit = scanner.current;
      if (unit == newline) {
        scanner.position++;
        atLineStart = true;
        continue;
      }
      if (isBlank(unit) || unit == carriageReturn) {
        scanner.position++;
        continue;
      }
      final startsLine = atLineStart;
      atLineStart = false;
      final afterDot = _afterDot;
      _afterDot = false;
      final afterTypeIntroducer = _afterTypeIntroducer;
      _afterTypeIntroducer = false;
      if (startsLine && unit == 0x23 && grammar.hasPreprocessor) {
        final name = scanner.skipBlanks(scanner.position + 1);
        scanner.take(nameEnd(scanner, name), CodeToken.keyword);
        _takeIncludedFile();
      } else if (_takeComment(unit) || _takeQuote(unit)) {
        continue;
      } else if (isDigit(unit) ||
          (unit == 0x2e &&
              !afterDot &&
              isDigit(scanner.at(scanner.position + 1)))) {
        scanner.take(numberEnd(scanner, scanner.position), CodeToken.number);
      } else if (grammar.startsName(unit)) {
        _takeName(afterDot, afterTypeIntroducer);
      } else if (unit == singleQuote &&
          (grammar.hasCharacterLiterals || grammar.hasLifetimes)) {
        _takeApostrophe(scanner.position);
      } else if (!_takeSigil(unit)) {
        _afterDot = unit == 0x2e && !afterDot;
        if (unit > space && unit < 0x7f) {
          scanner.take(scanner.position + 1, CodeToken.punctuation);
        } else {
          scanner.position++;
        }
      }
    }
  }

  /// Takes the `<file>` of an `#include <file>`.
  void _takeIncludedFile() {
    final start = scanner.skipBlanks(scanner.position);
    if (scanner.at(start) != 0x3c) {
      return;
    }
    var end = start + 1;
    while (true) {
      final unit = scanner.at(end);
      if (unit == -1 || unit == newline) {
        return;
      }
      end++;
      if (unit == 0x3e) {
        scanner.emit(start, end, CodeToken.string);
        scanner.position = end;
        return;
      }
    }
  }

  bool _takeComment(int unit) {
    if (grammar.commentsNeedBoundary &&
        scanner.position > _start &&
        !isWhitespace(scanner.at(scanner.position - 1))) {
      return false;
    }
    for (final (open, close) in grammar.blockComments) {
      if (unit == open.codeUnitAt(0) &&
          scanner.startsWith(open, scanner.position)) {
        scanner.take(
          _blockCommentEnd(open, close, scanner.position + open.length),
          CodeToken.comment,
        );
        return true;
      }
    }
    for (final open in grammar.lineComments) {
      if (unit == open.codeUnitAt(0) &&
          scanner.startsWith(open, scanner.position)) {
        scanner.take(scanner.lineEnd(scanner.position), CodeToken.comment);
        return true;
      }
    }
    return false;
  }

  int _blockCommentEnd(String open, String close, int index) {
    if (!grammar.nestsBlockComments) {
      return scanner.skipPast(close, index);
    }
    final openStart = open.codeUnitAt(0);
    final closeStart = close.codeUnitAt(0);
    var depth = 1;
    var end = index;
    while (end < scanner.limit) {
      final unit = scanner.at(end);
      if (unit == closeStart && scanner.startsWith(close, end)) {
        end += close.length;
        if (--depth == 0) {
          return end;
        }
      } else if (unit == openStart && scanner.startsWith(open, end)) {
        end += open.length;
        depth++;
      } else {
        end++;
      }
    }
    return scanner.limit;
  }

  QuoteRule? _quoteAt(int unit, int index) {
    for (final rule in grammar.quotes) {
      if (unit == rule.open.codeUnitAt(0) &&
          (rule.open.length == 1 || scanner.startsWith(rule.open, index))) {
        return rule;
      }
    }
    return null;
  }

  bool _takeQuote(int unit) {
    final rule = _quoteAt(unit, scanner.position);
    if (rule == null) {
      return false;
    }
    _takeQuoted(scanner.position, scanner.position, rule, isRaw: false);
    return true;
  }

  /// Takes the text [rule] quotes at [quote], with what belongs to it from
  /// [start] on.
  void _takeQuoted(
    int start,
    int quote,
    QuoteRule rule, {
    required bool isRaw,
  }) {
    final end = quotedEnd(
      scanner,
      quote,
      quoteLength: rule.open.length,
      close: rule.close,
      escapes: rule.escapes && (!isRaw || grammar.rawTextEscapesQuotes),
      multiline: rule.multiline,
    );
    var token = CodeToken.string;
    if (grammar.keyStrings && scanner.at(scanner.skipBlanks(end)) == 0x3a) {
      token = CodeToken.property;
    }
    scanner.emit(start, end, token);
    scanner.position = end;
  }

  void _takeName(bool afterDot, bool afterTypeIntroducer) {
    final start = scanner.position;
    var end = start + 1;
    while (grammar.continuesName(scanner.at(end))) {
      end++;
    }
    final next = scanner.at(end);
    final name = scanner.text(start, end);
    final word = grammar.ignoresCase ? name.toLowerCase() : name;
    if (end - start <= 3 && _takePrefixedQuote(start, end, next, name)) {
      return;
    }
    scanner.position = end;
    _afterTypeIntroducer =
        !afterDot &&
        grammar.keywords.contains(word) &&
        CodeGrammar._typeIntroducers.contains(word);
    final token = afterTypeIntroducer && !grammar.keywords.contains(word)
        ? CodeToken.type
        : _nameToken(word, start, end, next, afterDot);
    if (token != null) {
      scanner.emit(start, end, token);
    }
  }

  CodeToken? _nameToken(
    String word,
    int start,
    int end,
    int next,
    bool afterDot,
  ) {
    if (!afterDot) {
      if (grammar.keywords.contains(word)) return CodeToken.keyword;
      if (grammar.types.contains(word)) return CodeToken.type;
      if (grammar.constants.contains(word)) return CodeToken.constant;
      if (grammar.builtins.contains(word)) return CodeToken.function;
    }
    if (next == 0x21 && grammar.hasMacros && scanner.at(end + 1) != 0x3d) {
      return CodeToken.function;
    }
    if ((isBlank(next) ? scanner.at(scanner.skipBlanks(end)) : next) == 0x28) {
      return CodeToken.function;
    }
    if (grammar.capitalizedTypes && isUppercase(word.codeUnitAt(0))) {
      return _isAllCapitals(word) ? CodeToken.constant : CodeToken.type;
    }
    return afterDot && grammar.hasMembers ? CodeToken.property : null;
  }

  static bool _isAllCapitals(String word) {
    if (word.length < 2) {
      return false;
    }
    for (final unit in word.codeUnits) {
      if (!isUppercase(unit) && !isDigit(unit) && unit != 0x5f) {
        return false;
      }
    }
    return true;
  }

  bool _takePrefixedQuote(int start, int end, int next, String name) {
    if (grammar.quotePrefixes.isEmpty) {
      return false;
    }
    final prefix = name.toLowerCase();
    if (!grammar.quotePrefixes.contains(prefix)) {
      return false;
    }
    final isRaw = prefix.contains('r');
    if (grammar.hasHashedRawStrings && isRaw) {
      var quote = end;
      while (scanner.at(quote) == 0x23) {
        quote++;
      }
      if (scanner.at(quote) != doubleQuote) {
        return false;
      }
      final close = '"${'#' * (quote - end)}';
      scanner.work += close.length;
      scanner.position = start;
      scanner.take(
        quotedEnd(
          scanner,
          quote,
          quoteLength: 1,
          close: close,
          escapes: false,
          multiline: true,
        ),
        CodeToken.string,
      );
      return true;
    }
    if (next == singleQuote && grammar.hasCharacterLiterals) {
      return _takeApostrophe(start, apostrophe: end);
    }
    final rule = _quoteAt(next, end);
    if (rule == null) {
      return false;
    }
    _takeQuoted(start, end, rule, isRaw: isRaw);
    return true;
  }

  /// Takes the character literal or lifetime whose apostrophe is at
  /// [apostrophe], with what belongs to it from [start] on, or else only
  /// the apostrophe when it has no prefix.
  bool _takeApostrophe(int start, {int? apostrophe}) {
    final quote = apostrophe ?? start;
    final first = scanner.at(quote + 1);
    int? literalEnd;
    if (first == backslash) {
      literalEnd = quotedEnd(
        scanner,
        quote,
        quoteLength: 1,
        close: "'",
        escapes: true,
        multiline: false,
      );
    } else if (first != -1 && first != newline && first != singleQuote) {
      final isSurrogatePair = first >= 0xd800 && first < 0xdc00;
      final close = quote + (isSurrogatePair ? 3 : 2);
      if (scanner.at(close) == singleQuote) {
        literalEnd = close + 1;
      }
    }
    scanner.position = start;
    if (literalEnd != null && grammar.hasCharacterLiterals) {
      scanner.take(literalEnd, CodeToken.string);
      return true;
    }
    if (apostrophe != null) {
      return false;
    }
    if (grammar.hasLifetimes && isNameStart(first)) {
      scanner.take(nameEnd(scanner, quote + 1), CodeToken.type);
    } else {
      scanner.take(quote + 1, CodeToken.punctuation);
    }
    return true;
  }

  bool _takeSigil(int unit) {
    final token = grammar.sigils[unit];
    if (token == null) {
      return false;
    }
    final start = scanner.position;
    var name = start + 1;
    if (scanner.at(name) == unit) {
      name++;
    }
    final first = scanner.at(name);
    if (first == 0x7b && grammar.bracedSigils) {
      var end = name + 1;
      while (true) {
        final inner = scanner.at(end);
        if (inner == -1 || inner == newline) break;
        end++;
        if (inner == 0x7d) break;
      }
      scanner.take(end, token);
      return true;
    }
    if (!grammar.startsName(first) &&
        !(grammar.bracedSigils && isDigit(first))) {
      return false;
    }
    // A colon is only a sigil at the start of a word: `a ? b : c` and `a::b`
    // are not symbols.
    if (unit == 0x3a && start > _start) {
      final before = scanner.at(start - 1);
      if (before == 0x3a || grammar.continuesName(before)) {
        return false;
      }
    }
    var end = name + 1;
    while (grammar.continuesName(scanner.at(end))) {
      end++;
    }
    // `@name(…)` and `$name(…)` stay what the sigil makes of them.
    scanner.take(end, token);
    return true;
  }
}
