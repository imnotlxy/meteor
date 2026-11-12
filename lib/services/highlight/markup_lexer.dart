import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_grammar.dart';
import 'package:meteor/services/highlight/code_grammars.dart';
import 'package:meteor/services/highlight/code_scanner.dart';
import 'package:meteor/services/highlight/style_lexer.dart';

const int _lessThan = 0x3c;
const int _greaterThan = 0x3e;
const int _slash = 0x2f;
const int _ampersand = 0x26;

/// The longest character reference there is a point in looking for.
const int _maximumReferenceLength = 32;

/// Reads HTML and XML: tags, attributes, comments and character references,
/// and the scripts and styles of HTML in their own languages.
void scanMarkup(CodeScanner scanner) {
  while (!scanner.isDone) {
    final unit = scanner.current;
    if (unit == _lessThan) {
      _takeAngle(scanner);
    } else if (unit == _ampersand) {
      _takeReference(scanner);
    } else {
      scanner.position++;
    }
  }
}

void _takeAngle(CodeScanner scanner) {
  final start = scanner.position;
  final next = scanner.at(start + 1);
  if (next == 0x21) {
    if (scanner.startsWith('<!--', start)) {
      scanner.take(scanner.skipPast('-->', start + 4), CodeToken.comment);
    } else if (scanner.startsWith('<![CDATA[', start)) {
      scanner.take(scanner.skipPast(']]>', start + 9), CodeToken.string);
    } else {
      scanner.take(scanner.skipPast('>', start + 2), CodeToken.constant);
    }
  } else if (next == 0x3f) {
    scanner.take(scanner.skipPast('?>', start + 2), CodeToken.constant);
  } else if (isLetter(next) || next == 0x5f) {
    scanner.take(start + 1, CodeToken.punctuation);
    final name = _takeTagName(scanner);
    final isOpen = _takeAttributes(scanner);
    if (isOpen && name == 'script') {
      _takeEmbedded(scanner, '</script', (scanner) {
        scanGrammar(scanner, javascriptGrammar);
      });
    } else if (isOpen && name == 'style') {
      _takeEmbedded(scanner, '</style', scanStyle);
    }
  } else if (next == _slash && isLetter(scanner.at(start + 2))) {
    scanner.take(start + 2, CodeToken.punctuation);
    _takeTagName(scanner);
    _takeAttributes(scanner);
  } else {
    scanner.take(start + 1, CodeToken.punctuation);
  }
}

bool _isTagNamePart(int unit) =>
    isNamePart(unit) || unit == 0x2d || unit == 0x3a || unit == 0x2e;

/// Takes the name of a tag and returns it in lowercase if it may be one
/// whose content is in another language.
String? _takeTagName(CodeScanner scanner) {
  final start = scanner.position;
  var end = start;
  while (_isTagNamePart(scanner.at(end))) {
    end++;
  }
  scanner.take(end, CodeToken.keyword);
  return end - start == 5 || end - start == 6
      ? scanner.text(start, end).toLowerCase()
      : null;
}

/// Takes what a tag holds after its name, up to its end, and tells whether
/// content follows it.
bool _takeAttributes(CodeScanner scanner) {
  while (!scanner.isDone) {
    final unit = scanner.current;
    if (unit == _greaterThan) {
      scanner.take(scanner.position + 1, CodeToken.punctuation);
      return true;
    } else if (unit == _slash &&
        scanner.at(scanner.position + 1) == _greaterThan) {
      scanner.take(scanner.position + 2, CodeToken.punctuation);
      return false;
    } else if (unit == doubleQuote || unit == singleQuote) {
      scanner.take(
        quotedEnd(
          scanner,
          scanner.position,
          quoteLength: 1,
          close: unit == doubleQuote ? '"' : "'",
          escapes: false,
          multiline: true,
        ),
        CodeToken.string,
      );
    } else if (unit == 0x3d) {
      scanner.take(scanner.position + 1, CodeToken.punctuation);
      var end = scanner.position;
      while (true) {
        final value = scanner.at(end);
        if (value == -1 ||
            isWhitespace(value) ||
            value == _greaterThan ||
            value == doubleQuote ||
            value == singleQuote) {
          break;
        }
        end++;
      }
      scanner.take(end, CodeToken.string);
    } else if (_isTagNamePart(unit) || unit == 0x40) {
      var end = scanner.position + 1;
      while (_isTagNamePart(scanner.at(end))) {
        end++;
      }
      scanner.take(end, CodeToken.property);
    } else if (unit == _lessThan) {
      // A tag that never ended.
      return false;
    } else {
      scanner.position++;
    }
  }
  return false;
}

/// Reads what comes before [closingTag], which is in lowercase, with [scan].
void _takeEmbedded(
  CodeScanner scanner,
  String closingTag,
  void Function(CodeScanner scanner) scan,
) {
  var end = scanner.position;
  while (end < scanner.limit &&
      !(scanner.at(end) == _lessThan &&
          scanner.startsWithIgnoringCase(closingTag, end))) {
    end++;
  }
  final outerLimit = scanner.limit;
  scanner.limit = end;
  scan(scanner);
  scanner.limit = outerLimit;
  scanner.position = end;
}

void _takeReference(CodeScanner scanner) {
  final start = scanner.position;
  var end = start + 1;
  if (scanner.at(end) == 0x23) {
    end++;
  }
  final nameStart = end;
  while (end - start < _maximumReferenceLength) {
    final unit = scanner.at(end);
    if (!isLetter(unit) && !isDigit(unit)) {
      break;
    }
    end++;
  }
  if (end > nameStart && scanner.at(end) == 0x3b) {
    scanner.take(end + 1, CodeToken.constant);
  } else {
    scanner.position = start + 1;
  }
}
