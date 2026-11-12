import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_scanner.dart';

const int _hash = 0x23;
const int _colon = 0x3a;
const int _comma = 0x2c;
const int _openBracket = 0x5b;
const int _closeBracket = 0x5d;
const int _openBrace = 0x7b;
const int _closeBrace = 0x7d;

const Set<String> _tomlConstants = {'true', 'false', 'inf', 'nan'};

const Set<String> _yamlConstants = {
  'true',
  'false',
  'null',
  'yes',
  'no',
  'on',
  'off',
  '~',
};

/// The longest word that is looked up among the constants.
const int _maximumConstantLength = 5;

int _quoteEnd(CodeScanner scanner, int index) {
  final quote = scanner.at(index);
  final isDouble = quote == doubleQuote;
  final triple = isDouble ? '"""' : "'''";
  final isTriple = scanner.startsWith(triple, index);
  return quotedEnd(
    scanner,
    index,
    quoteLength: isTriple ? 3 : 1,
    close: isTriple ? triple : (isDouble ? '"' : "'"),
    escapes: isDouble,
    multiline: isTriple,
  );
}

bool _isQuote(int unit) => unit == doubleQuote || unit == singleQuote;

/// Whether the text from [start] to [end] reads as a number or a date: one
/// word that starts like a number.
bool _looksNumeric(CodeScanner scanner, int start, int end) {
  final first = scanner.at(start);
  final isSigned = first == 0x2b || first == 0x2d || first == 0x2e;
  if (!isDigit(first) &&
      !(isSigned && end - start > 1 && isDigit(scanner.at(start + 1)))) {
    return false;
  }
  for (var index = start; index < end; index++) {
    if (isBlank(scanner.at(index))) {
      return false;
    }
  }
  return true;
}

/// Reads TOML and INI files: tables, the keys of their lines, and values.
void scanToml(CodeScanner scanner) {
  // What the open brackets and braces of a value are, innermost last.
  final open = <int>[];
  var expectsKey = true;
  while (!scanner.isDone) {
    final start = scanner.position;
    final unit = scanner.current;
    if (unit == newline) {
      scanner.position++;
      if (open.isEmpty) {
        expectsKey = true;
      }
    } else if (isBlank(unit) || unit == carriageReturn) {
      scanner.position++;
    } else if (unit == _hash || (unit == 0x3b && expectsKey)) {
      scanner.take(scanner.lineEnd(start), CodeToken.comment);
    } else if (expectsKey && open.isEmpty && unit == _openBracket) {
      var end = start;
      var last = start;
      while (true) {
        final inner = scanner.at(end);
        if (inner == -1 || inner == newline || inner == _hash) break;
        end++;
        if (inner == _closeBracket) last = end;
      }
      scanner.take(last == start ? end : last, CodeToken.type);
    } else if (expectsKey) {
      _takeTomlKey(scanner);
      expectsKey = false;
    } else if (_isQuote(unit)) {
      scanner.take(_quoteEnd(scanner, start), CodeToken.string);
    } else if (unit == _openBracket || unit == _openBrace) {
      open.add(unit);
      expectsKey = unit == _openBrace;
      scanner.take(start + 1, CodeToken.punctuation);
    } else if (unit == _closeBracket || unit == _closeBrace) {
      if (open.isNotEmpty) {
        open.removeLast();
      }
      scanner.take(start + 1, CodeToken.punctuation);
    } else if (unit == _comma) {
      expectsKey = open.isNotEmpty && open.last == _openBrace;
      scanner.take(start + 1, CodeToken.punctuation);
    } else if (unit == 0x3d) {
      scanner.take(start + 1, CodeToken.punctuation);
    } else {
      var end = start + 1;
      while (true) {
        final inner = scanner.at(end);
        if (inner == -1 ||
            isWhitespace(inner) ||
            inner == _comma ||
            inner == _closeBracket ||
            inner == _closeBrace ||
            inner == _hash) {
          break;
        }
        end++;
      }
      scanner.position = end;
      if (_looksNumeric(scanner, start, end)) {
        scanner.emit(start, end, CodeToken.number);
      } else if (end - start <= _maximumConstantLength &&
          _tomlConstants.contains(scanner.text(start, end))) {
        scanner.emit(start, end, CodeToken.constant);
      }
    }
  }
}

/// Takes a key and the `=` after it, if the line has one.
void _takeTomlKey(CodeScanner scanner) {
  final start = scanner.position;
  var end = start;
  var keyEnd = start;
  while (true) {
    final unit = scanner.at(end);
    if (unit == -1 || unit == newline || unit == 0x3d || unit == _closeBrace) {
      break;
    }
    if (_isQuote(unit)) {
      end = quotedEnd(
        scanner,
        end,
        quoteLength: 1,
        close: unit == doubleQuote ? '"' : "'",
        escapes: unit == doubleQuote,
        multiline: false,
      );
      keyEnd = end;
    } else {
      end++;
      if (!isBlank(unit) && unit != carriageReturn) {
        keyEnd = end;
      }
    }
  }
  if (scanner.at(end) == 0x3d) {
    scanner.emit(start, keyEnd, CodeToken.property);
  }
  scanner.position = end;
}

/// Reads YAML: keys, quoted and plain values, comments, and the text of
/// block scalars.
void scanYaml(CodeScanner scanner) {
  var flowDepth = 0;
  // The indentation of the line that started a block scalar, whose text is
  // every line indented further.
  int? blockScalarIndentation;
  while (!scanner.isDone) {
    final lineStart = scanner.position;
    var start = scanner.skipBlanks(lineStart);
    final indentation = start - lineStart;
    if (blockScalarIndentation != null && flowDepth == 0) {
      final first = scanner.at(start);
      if (first == newline ||
          first == -1 ||
          indentation > blockScalarIndentation) {
        scanner.take(scanner.lineEnd(start), CodeToken.string);
        scanner.position++;
        continue;
      }
      blockScalarIndentation = null;
    }
    if (indentation == 0 &&
        (scanner.startsWith('---', start) ||
            scanner.startsWith('...', start))) {
      scanner.position = start;
      scanner.take(start + 3, CodeToken.punctuation);
      start += 3;
    }
    scanner.position = start;
    // A plain scalar may be a key where a node starts, which in a block is
    // once per line, after the marks of the sequences it is an entry of.
    var mayBeKey = true;
    while (true) {
      start = scanner.skipBlanks(scanner.position);
      scanner.position = start;
      final unit = scanner.at(start);
      if (unit == -1 || unit == newline) {
        break;
      }
      final next = scanner.at(start + 1);
      final endsWord = next == -1 || isWhitespace(next);
      if (unit == _hash) {
        scanner.take(scanner.lineEnd(start), CodeToken.comment);
      } else if ((unit == 0x2d || unit == 0x3f || unit == _colon) && endsWord) {
        scanner.take(start + 1, CodeToken.punctuation);
      } else if (_isQuote(unit)) {
        final end = quotedEnd(
          scanner,
          start,
          quoteLength: 1,
          close: unit == doubleQuote ? '"' : "'",
          escapes: unit == doubleQuote,
          multiline: true,
        );
        final isKey = mayBeKey && scanner.at(scanner.skipBlanks(end)) == _colon;
        scanner.take(end, isKey ? CodeToken.property : CodeToken.string);
        mayBeKey = flowDepth > 0;
      } else if (unit == _openBracket || unit == _openBrace) {
        flowDepth++;
        mayBeKey = true;
        scanner.take(start + 1, CodeToken.punctuation);
      } else if ((unit == _closeBracket || unit == _closeBrace) &&
          flowDepth > 0) {
        flowDepth--;
        scanner.take(start + 1, CodeToken.punctuation);
      } else if (unit == _comma && flowDepth > 0) {
        mayBeKey = true;
        scanner.take(start + 1, CodeToken.punctuation);
      } else if ((unit == 0x7c || unit == 0x3e) && flowDepth == 0) {
        blockScalarIndentation = indentation;
        scanner.take(scanner.lineEnd(start), CodeToken.punctuation);
      } else {
        _takePlainScalar(scanner, flowDepth > 0, mayBeKey);
        mayBeKey = flowDepth > 0;
      }
    }
    scanner.position++;
  }
}

void _takePlainScalar(CodeScanner scanner, bool inFlow, bool mayBeKey) {
  final start = scanner.position;
  final first = scanner.at(start);
  var end = start;
  var textEnd = start;
  var isKey = false;
  // Anchors, aliases and tags are one word before the node they belong to.
  final isMark = first == 0x26 || first == 0x2a || first == 0x21;
  while (true) {
    final unit = scanner.at(end);
    if (unit == -1 || unit == newline || (isMark && isBlank(unit))) {
      break;
    }
    if (unit == _colon) {
      final next = scanner.at(end + 1);
      if (next == -1 || isWhitespace(next)) {
        isKey = mayBeKey;
        break;
      }
    } else if (unit == _hash && end > start && isBlank(scanner.at(end - 1))) {
      break;
    } else if (inFlow &&
        (unit == _comma || unit == _closeBracket || unit == _closeBrace)) {
      break;
    }
    end++;
    if (!isBlank(unit) && unit != carriageReturn) {
      textEnd = end;
    }
  }
  scanner.position = end > start ? end : start + 1;
  if (isKey) {
    scanner.emit(start, textEnd, CodeToken.property);
  } else if (first == 0x26 || first == 0x2a) {
    scanner.emit(start, textEnd, CodeToken.constant);
  } else if (first == 0x21) {
    scanner.emit(start, textEnd, CodeToken.type);
  } else if (_looksNumeric(scanner, start, textEnd)) {
    scanner.emit(start, textEnd, CodeToken.number);
  } else if (textEnd - start <= _maximumConstantLength &&
      _yamlConstants.contains(scanner.text(start, textEnd).toLowerCase())) {
    scanner.emit(start, textEnd, CodeToken.constant);
  }
}
