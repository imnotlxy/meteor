import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_scanner.dart';

bool _startsStyleName(int unit) => isNameStart(unit) || unit == 0x2d;

bool _continuesStyleName(int unit) => isNamePart(unit) || unit == 0x2d;

int _styleNameEnd(CodeScanner scanner, int index) {
  var end = index;
  while (_continuesStyleName(scanner.at(end))) {
    end++;
  }
  return end;
}

/// Whether the statement that starts at [index] is a rule with a block of
/// its own rather than a declaration, which is whether a `{` comes before
/// it ends. Statements do not overlap, so looking ahead once for each reads
/// the code once more at most.
bool _startsRule(CodeScanner scanner, int index) {
  var end = index;
  while (true) {
    final unit = scanner.at(end);
    if (unit == 0x7b) {
      return true;
    }
    if (unit == -1 || unit == 0x7d || unit == 0x3b) {
      return false;
    }
    end++;
  }
}

/// Reads CSS: selectors before blocks, and properties with their values
/// inside of them.
void scanStyle(CodeScanner scanner) {
  var parenthesisDepth = 0;
  var inValue = false;
  var inSelector = false;
  var startsStatement = true;
  var inAttribute = false;
  while (!scanner.isDone) {
    final start = scanner.position;
    final unit = scanner.current;
    final next = scanner.at(start + 1);
    if (isWhitespace(unit)) {
      scanner.position++;
      continue;
    }
    if (unit == 0x2f && next == 0x2a) {
      scanner.take(scanner.skipPast('*/', start + 2), CodeToken.comment);
      continue;
    }
    if (startsStatement) {
      startsStatement = false;
      inSelector = _startsRule(scanner, start);
    }
    if (unit == doubleQuote || unit == singleQuote) {
      scanner.take(
        quotedEnd(
          scanner,
          start,
          quoteLength: 1,
          close: unit == doubleQuote ? '"' : "'",
          escapes: true,
          multiline: false,
        ),
        CodeToken.string,
      );
    } else if (unit == 0x7b || unit == 0x7d || unit == 0x3b) {
      startsStatement = true;
      inAttribute = false;
      inValue = false;
      parenthesisDepth = 0;
      scanner.take(start + 1, CodeToken.punctuation);
    } else if (unit == 0x28 || unit == 0x29) {
      if (unit == 0x28) {
        parenthesisDepth++;
      } else if (parenthesisDepth > 0) {
        parenthesisDepth--;
      }
      scanner.take(start + 1, CodeToken.punctuation);
    } else if (unit == 0x3a) {
      scanner.take(start + 1, CodeToken.punctuation);
      if (!inSelector && parenthesisDepth == 0) {
        inValue = true;
      } else if (parenthesisDepth == 0) {
        var name = scanner.position;
        if (scanner.at(name) == 0x3a) {
          scanner.take(++name, CodeToken.punctuation);
        }
        scanner.take(_styleNameEnd(scanner, name), CodeToken.function);
      }
    } else if (unit == 0x40 && _startsStyleName(next)) {
      scanner.take(_styleNameEnd(scanner, start + 1), CodeToken.keyword);
    } else if (unit == 0x21 && isLetter(next)) {
      scanner.take(_styleNameEnd(scanner, start + 1), CodeToken.keyword);
    } else if (unit == 0x23 && _continuesStyleName(next)) {
      scanner.take(
        _styleNameEnd(scanner, start + 1),
        inValue || parenthesisDepth > 0 ? CodeToken.number : CodeToken.type,
      );
    } else if (isDigit(unit) ||
        ((unit == 0x2e || unit == 0x2d || unit == 0x2b) && isDigit(next)) ||
        (unit == 0x2d && next == 0x2e && isDigit(scanner.at(start + 2)))) {
      var end = numberEnd(scanner, isDigit(unit) ? start : start + 1);
      if (scanner.at(end) == 0x25) {
        end++;
      }
      scanner.take(end, CodeToken.number);
    } else if (unit == 0x2e && _startsStyleName(next) && !inValue) {
      scanner.take(_styleNameEnd(scanner, start + 1), CodeToken.type);
    } else if (unit == 0x5b || unit == 0x5d) {
      inAttribute = unit == 0x5b;
      scanner.take(start + 1, CodeToken.punctuation);
    } else if (_startsStyleName(unit)) {
      final end = _styleNameEnd(scanner, start);
      final after = scanner.at(end);
      scanner.position = end;
      if (inAttribute) {
        scanner.emit(start, end, CodeToken.property);
      } else if (unit == 0x2d && end == start + 1) {
        scanner.emit(start, end, CodeToken.punctuation);
      } else if (after == 0x28) {
        scanner.emit(start, end, CodeToken.function);
      } else if (parenthesisDepth > 0) {
        if (after == 0x3a) {
          scanner.emit(start, end, CodeToken.property);
        }
      } else if (!inValue) {
        scanner.emit(
          start,
          end,
          inSelector ? CodeToken.keyword : CodeToken.property,
        );
      }
    } else if (unit > space && unit < 0x7f) {
      scanner.take(start + 1, CodeToken.punctuation);
    } else {
      scanner.position++;
    }
  }
}
