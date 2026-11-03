/// Where `:shortcode:` emoji appear in plain text, shared by the composer's
/// completion and the sender so that whatever stays quiet while typing stays
/// text when sent.
///
/// A colon opens a shortcode only at the start of a word, or right after
/// another complete shortcode as in `:blob::smile:`; never right after a
/// word character (`a:bc`, `12:30`, `std::string`) nor inside a URL. Code and
/// links are judged by the callers, see [richCodeOrLinkCovers] and
/// `markdownCodeOrLinkCoverage`.
library;

import 'formatted_text.dart';

/// A `:shortcode:` in the text, colons included in `[start, end)`.
typedef ShortcodeToken = ({int start, int end, String shortcode});

final _shortcodeCharacter = RegExp(r'[\p{L}\p{N}_+\-]', unicode: true);
final _wordCharacter = RegExp(r'[\p{L}\p{N}_]', unicode: true);
final _whitespace = RegExp(r'\s');

/// Where the colon of the shortcode characters ending at [end] is.
int? shortcodeColonBefore(String source, int end) {
  var index = end;
  while (index > 0 && _shortcodeCharacter.hasMatch(source[index - 1])) {
    index--;
  }
  if (index == end || index == 0 || source[index - 1] != ':') {
    return null;
  }
  return index - 1;
}

/// The `:shortcode:` whose closing colon is the character right before
/// [end], ignoring code and links.
ShortcodeToken? shortcodeTokenEndingAt(String source, int end) {
  if (end < 1 || end > source.length || source[end - 1] != ':') {
    return null;
  }
  final start = _completedShortcodeStart(source, end - 1);
  if (start == null) {
    return null;
  }
  return (
    start: start,
    end: end,
    shortcode: source.substring(start + 1, end - 1),
  );
}

/// Every complete `:shortcode:` in [source], ignoring code and links.
List<ShortcodeToken> shortcodeTokensIn(String source) {
  final tokens = <ShortcodeToken>[];
  var index = source.indexOf(':');
  while (index >= 0) {
    final next = source.indexOf(':', index + 1);
    if (next < 0) {
      break;
    }
    if (shortcodeTokenEndingAt(source, next + 1) case final token?
        when token.start == index) {
      tokens.add(token);
      index = source.indexOf(':', next + 1);
    } else {
      index = next;
    }
  }
  return tokens;
}

/// The opening colon of a complete shortcode whose closing colon is at
/// [closingColon].
int? _completedShortcodeStart(String source, int closingColon) {
  final start = shortcodeColonBefore(source, closingColon);
  if (start == null || !canOpenShortcode(source, start)) {
    return null;
  }
  return start;
}

/// Whether the colon at [colon] can open a shortcode.
bool canOpenShortcode(String source, int colon) {
  if (colon == 0) {
    return true;
  }
  final previous = _characterBefore(source, colon);
  if (previous == ':') {
    return _completedShortcodeStart(source, colon - 1) != null;
  }
  if (_wordCharacter.hasMatch(previous)) {
    return false;
  }
  final wordStart = source.lastIndexOf(_whitespace, colon) + 1;
  return !source.substring(wordStart, colon).contains('://');
}

/// The code point ending at [end], both halves of a surrogate pair.
String _characterBefore(String source, int end) {
  final last = source.codeUnitAt(end - 1);
  final isLowSurrogate = last >= 0xDC00 && last <= 0xDFFF;
  return source.substring(isLowSurrogate && end >= 2 ? end - 2 : end - 1, end);
}

/// Whether rich inline code, a code block or a link overlaps
/// `[start, end)`.
bool richCodeOrLinkCovers(FormattedText text, int start, int end) =>
    text.spans.any(
      (span) =>
          (span.format == TextFormat.code || span.format == TextFormat.link) &&
          span.start < end &&
          start < span.end,
    );

final _shortcodeOpening = RegExp(r':[\p{L}\p{N}_+\-]', unicode: true);

/// Whether [source] has a colon followed by a shortcode character, the
/// cheapest sign that it may hold or be typing a shortcode.
bool mayContainShortcode(String source) => _shortcodeOpening.hasMatch(source);
