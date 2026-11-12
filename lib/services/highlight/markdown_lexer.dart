import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_scanner.dart';

const int _hash = 0x23;
const int _tilde = 0x7e;
const int _asterisk = 0x2a;
const int _underscore = 0x5f;

/// Reads Markdown, of which only the marks stand out: headings, code, and
/// what marks lists, quotes, emphasis and links.
void scanMarkdown(CodeScanner scanner) {
  while (!scanner.isDone) {
    final lineStart = scanner.position;
    final start = scanner.skipBlanks(lineStart);
    final unit = scanner.at(start);
    final fenceLength =
        (unit == backtick || unit == _tilde) && start - lineStart < 4
        ? _runEnd(scanner, start) - start
        : 0;
    if (fenceLength >= 3) {
      scanner.take(_fenceEnd(scanner, unit, fenceLength), CodeToken.string);
      continue;
    }
    if (unit == _hash) {
      final end = _runEnd(scanner, start);
      final after = scanner.at(end);
      if (end - start <= 6 &&
          (isBlank(after) || after == newline || after == -1)) {
        scanner.position = lineStart;
        scanner.take(scanner.lineEnd(end), CodeToken.keyword);
        scanner.position++;
        continue;
      }
    }
    scanner.position = start;
    _takeLineMarks(scanner);
    _takeInline(scanner);
    scanner.position++;
  }
}

/// The end of the run of the code unit at [index].
int _runEnd(CodeScanner scanner, int index) {
  final unit = scanner.at(index);
  var end = index + 1;
  while (scanner.at(end) == unit) {
    end++;
  }
  return end;
}

/// The end of the fenced code whose opening fence of [length] times [fence]
/// is on the line at the position: past the line of the closing fence.
int _fenceEnd(CodeScanner scanner, int fence, int length) {
  var lineStart = scanner.lineEnd(scanner.position) + 1;
  while (lineStart < scanner.limit) {
    final start = scanner.skipBlanks(lineStart);
    if (scanner.at(start) == fence) {
      final end = _runEnd(scanner, start);
      final lineEnd = scanner.lineEnd(end);
      if (end - start >= length && scanner.skipBlanks(end) >= lineEnd) {
        return lineEnd;
      }
      lineStart = lineEnd + 1;
    } else {
      lineStart = scanner.lineEnd(start) + 1;
    }
  }
  return scanner.limit;
}

/// Takes the quote and list marks a line starts with.
void _takeLineMarks(CodeScanner scanner) {
  while (true) {
    final start = scanner.position;
    final unit = scanner.at(start);
    var end = start;
    if (unit == 0x3e) {
      end = start + 1;
    } else if ((unit == 0x2d || unit == 0x2b || unit == _asterisk) &&
        isBlank(scanner.at(start + 1))) {
      end = start + 1;
    } else if (isDigit(unit)) {
      var digits = start + 1;
      while (isDigit(scanner.at(digits))) {
        digits++;
      }
      final mark = scanner.at(digits);
      if ((mark == 0x2e || mark == 0x29) && isBlank(scanner.at(digits + 1))) {
        end = digits + 1;
      }
    }
    if (end == start) {
      return;
    }
    scanner.take(end, CodeToken.punctuation);
    scanner.position = scanner.skipBlanks(end);
  }
}

/// Takes the marks in the rest of the line, up to its end.
void _takeInline(CodeScanner scanner) {
  // Code ends at the next run of as many backticks as it started with. That
  // run is looked up here for every run of the line at once, since looking
  // for it from each run in turn would read the line over and over.
  Map<int, int>? closingRuns;
  while (true) {
    final start = scanner.position;
    final unit = scanner.at(start);
    if (unit == -1 || unit == newline) {
      return;
    }
    if (unit == backslash) {
      scanner.position = scanner.at(start + 1) == newline
          ? start + 1
          : start + 2;
    } else if (unit == backtick) {
      closingRuns ??= _closingBacktickRuns(scanner, start);
      final end = _runEnd(scanner, start);
      final closing = closingRuns[start];
      if (closing == null) {
        scanner.position = end;
      } else {
        scanner.take(closing + (end - start), CodeToken.string);
      }
    } else if (unit == _asterisk || unit == _underscore || unit == _tilde) {
      scanner.take(_runEnd(scanner, start), CodeToken.punctuation);
    } else if (unit == 0x5b || unit == 0x21 && scanner.at(start + 1) == 0x5b) {
      scanner.take(start + (unit == 0x5b ? 1 : 2), CodeToken.punctuation);
    } else if (unit == 0x5d) {
      scanner.take(start + 1, CodeToken.punctuation);
      if (scanner.at(start + 1) == 0x28) {
        scanner.take(start + 2, CodeToken.punctuation);
        var end = start + 2;
        while (true) {
          final inner = scanner.at(end);
          if (inner == -1 || inner == newline || inner == 0x29) break;
          end++;
        }
        scanner.take(end, CodeToken.string);
        if (scanner.at(end) == 0x29) {
          scanner.take(end + 1, CodeToken.punctuation);
        }
      }
    } else {
      scanner.position++;
    }
  }
}

/// For the start of every run of backticks from [index] to the end of the
/// line, the start of the next run of the same length, if there is one.
Map<int, int> _closingBacktickRuns(CodeScanner scanner, int index) {
  final closingRuns = <int, int>{};
  final lastRunOfLength = <int, int>{};
  var position = index;
  while (true) {
    final unit = scanner.at(position);
    if (unit == -1 || unit == newline) {
      return closingRuns;
    }
    if (unit != backtick) {
      position++;
      continue;
    }
    final end = _runEnd(scanner, position);
    final opening = lastRunOfLength[end - position];
    if (opening != null) {
      closingRuns[opening] = position;
    }
    lastRunOfLength[end - position] = position;
    position = end;
  }
}
