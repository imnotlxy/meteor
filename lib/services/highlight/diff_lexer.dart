import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_scanner.dart';

/// Reads a diff, which is told line by line from how each line starts.
void scanDiff(CodeScanner scanner) {
  while (!scanner.isDone) {
    final start = scanner.position;
    final token = _lineToken(scanner, start);
    final end = scanner.lineEnd(start);
    if (token != null) {
      scanner.emit(start, end, token);
    }
    scanner.position = end + 1;
  }
}

CodeToken? _lineToken(CodeScanner scanner, int start) {
  switch (scanner.at(start)) {
    case 0x2b:
      return _isFileLine(scanner, '+++', start)
          ? CodeToken.comment
          : CodeToken.inserted;
    case 0x2d:
      return _isFileLine(scanner, '---', start)
          ? CodeToken.comment
          : CodeToken.deleted;
    case 0x40:
      return scanner.startsWith('@@', start) ? CodeToken.function : null;
    case 0x64:
      return scanner.startsWith('diff ', start) ? CodeToken.comment : null;
    case 0x69:
      return scanner.startsWith('index ', start) ? CodeToken.comment : null;
    default:
      return null;
  }
}

/// Whether the line names a file, like `--- a/file`, or separates two.
bool _isFileLine(CodeScanner scanner, String marker, int start) {
  if (!scanner.startsWith(marker, start)) {
    return false;
  }
  final after = scanner.at(start + marker.length);
  return after == space || after == -1 || after == newline;
}
