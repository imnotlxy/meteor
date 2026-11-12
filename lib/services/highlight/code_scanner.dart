import 'package:meteor/models/code_highlight.dart';

const int newline = 0x0a;
const int carriageReturn = 0x0d;
const int space = 0x20;
const int tab = 0x09;
const int doubleQuote = 0x22;
const int singleQuote = 0x27;
const int backslash = 0x5c;
const int backtick = 0x60;

/// What every lexer reads the code through and reports its tokens to.
///
/// Lexers only ever move forward and look a bounded distance ahead, which is
/// what keeps them linear in the length of the code. [work] counts what they
/// read, so that tests can hold them to it without measuring time.
class CodeScanner {
  CodeScanner(this.source) : limit = source.length;

  final String source;

  /// Where the code being read ends, which is before the end of [source]
  /// while a lexer reads code embedded in another language.
  int limit;

  int position = 0;

  /// The code units read so far.
  int work = 0;

  /// `start, end, token` for every token, in the order of the code.
  final List<int> runs = [];

  bool get isDone => position >= limit;

  /// The code unit at [index], or -1 past the end.
  int at(int index) {
    work++;
    return index < limit ? source.codeUnitAt(index) : -1;
  }

  int get current => at(position);

  bool startsWith(String text, int index) {
    if (index + text.length > limit) {
      work++;
      return false;
    }
    for (var offset = 0; offset < text.length; offset++) {
      work++;
      if (source.codeUnitAt(index + offset) != text.codeUnitAt(offset)) {
        return false;
      }
    }
    return true;
  }

  /// [startsWith] for an all lowercase [text], whatever the case of the code.
  bool startsWithIgnoringCase(String text, int index) {
    if (index + text.length > limit) {
      work++;
      return false;
    }
    for (var offset = 0; offset < text.length; offset++) {
      work++;
      if (toLowerCase(source.codeUnitAt(index + offset)) !=
          text.codeUnitAt(offset)) {
        return false;
      }
    }
    return true;
  }

  String text(int start, int end) {
    work += end - start;
    return source.substring(start, end);
  }

  /// The first line end at or after [index], or [limit].
  int lineEnd(int index) {
    var end = index;
    while (end < limit && at(end) != newline) {
      end++;
    }
    return end;
  }

  /// The first code unit at or after [index] that is not a space or a tab.
  int skipBlanks(int index) {
    var end = index;
    while (isBlank(at(end))) {
      end++;
    }
    return end;
  }

  /// Where [close] ends when it is found at or after [index], or [limit].
  int skipPast(String close, int index) {
    final first = close.codeUnitAt(0);
    var end = index;
    while (end < limit) {
      if (at(end) == first && startsWith(close, end)) {
        return end + close.length;
      }
      end++;
    }
    return limit;
  }

  void emit(int start, int end, CodeToken token) {
    if (start >= end) {
      return;
    }
    final count = runs.length;
    if (count > 0 &&
        runs[count - 1] == token.index &&
        runs[count - 2] == start) {
      runs[count - 2] = end;
    } else {
      runs
        ..add(start)
        ..add(end)
        ..add(token.index);
    }
  }

  /// Reports everything from [position] to [end] as [token] and moves there.
  void take(int end, CodeToken token) {
    emit(position, end, token);
    position = end;
  }
}

bool isBlank(int unit) => unit == space || unit == tab;

bool isWhitespace(int unit) =>
    unit == space || unit == tab || unit == newline || unit == carriageReturn;

bool isDigit(int unit) => unit >= 0x30 && unit <= 0x39;

bool isLetter(int unit) =>
    (unit >= 0x61 && unit <= 0x7a) || (unit >= 0x41 && unit <= 0x5a);

bool isUppercase(int unit) => unit >= 0x41 && unit <= 0x5a;

/// Whether [unit] may start a name. Everything outside ASCII may, which
/// keeps names in other scripts in one piece.
bool isNameStart(int unit) => isLetter(unit) || unit == 0x5f || unit >= 0x80;

bool isNamePart(int unit) => isNameStart(unit) || isDigit(unit);

int toLowerCase(int unit) => isUppercase(unit) ? unit + 0x20 : unit;

/// The end of the name that starts at [index].
int nameEnd(CodeScanner scanner, int index) {
  var end = index;
  while (isNamePart(scanner.at(end))) {
    end++;
  }
  return end;
}

/// The end of the number that starts at [index]: digits with whatever
/// letters, separators, fraction and exponent hang on to them.
int numberEnd(CodeScanner scanner, int index) {
  var end = index;
  var isHexadecimal = false;
  if (scanner.at(end) == 0x30 && toLowerCase(scanner.at(end + 1)) == 0x78) {
    isHexadecimal = true;
    end += 2;
  }
  while (true) {
    final unit = scanner.at(end);
    if (isDigit(unit) || isLetter(unit) || unit == 0x5f) {
      end++;
      if (!isHexadecimal && toLowerCase(unit) == 0x65) {
        final sign = scanner.at(end);
        if ((sign == 0x2b || sign == 0x2d) && isDigit(scanner.at(end + 1))) {
          end++;
        }
      }
    } else if (unit == 0x2e && isDigit(scanner.at(end + 1))) {
      end++;
    } else {
      return end;
    }
  }
}

/// The end of the quoted text that starts at [index] with a quote of
/// [quoteLength] code units and ends with [close], at the end of the line
/// unless it is [multiline], or at the end of the code.
int quotedEnd(
  CodeScanner scanner,
  int index, {
  required int quoteLength,
  required String close,
  required bool escapes,
  required bool multiline,
}) {
  final closeStart = close.codeUnitAt(0);
  var end = index + quoteLength;
  while (true) {
    final unit = scanner.at(end);
    if (unit == -1) {
      return scanner.limit;
    }
    if (unit == backslash && escapes) {
      end += scanner.at(end + 1) == -1 ? 1 : 2;
    } else if (unit == newline && !multiline) {
      return end;
    } else if (unit == closeStart &&
        (close.length == 1 || scanner.startsWith(close, end))) {
      return end + close.length;
    } else {
      end++;
    }
  }
}
