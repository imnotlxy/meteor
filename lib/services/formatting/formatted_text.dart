/// Plain text plus styled ranges, the document model behind the rich message
/// composer.
///
/// Inline formats (bold, italic, …) cover arbitrary character ranges. Quote is
/// a block format: when serialized, its ranges are widened to whole lines.
library;

import 'package:meta/meta.dart';

enum TextFormat {
  bold,
  italic,
  underline,
  strikethrough,
  spoiler,
  code,
  link,
  quote;

  /// Whether typing right after the end of a span continues the format.
  ///
  /// Like most rich text editors, links and inline code stop at their end so
  /// that text typed after them comes out plain.
  bool get extendsAtEnd => this != code && this != link;
}

@immutable
class FormatSpan {
  const FormatSpan(
    this.format,
    this.start,
    this.end, {
    this.url,
    this.reason,
    this.isLiteral = false,
    this.language,
  }) : assert(start <= end);

  final TextFormat format;
  final int start;
  final int end;

  /// Link target, only set for [TextFormat.link].
  final String? url;

  /// Optional spoiler reason, only set for [TextFormat.spoiler].
  final String? reason;

  /// Only set for a [TextFormat.quote] of another message: its text is that
  /// message's and is taken as is, not read as Markdown.
  final bool isLiteral;

  /// The language a code block names, only set for a [TextFormat.code] that
  /// came from a block with one.
  final String? language;

  bool get isEmpty => start >= end;

  bool hasSameStyle(FormatSpan other) =>
      format == other.format &&
      url == other.url &&
      reason == other.reason &&
      isLiteral == other.isLiteral &&
      language == other.language;

  FormatSpan copyWith({int? start, int? end}) => FormatSpan(
    format,
    start ?? this.start,
    end ?? this.end,
    url: url,
    reason: reason,
    isLiteral: isLiteral,
    language: language,
  );

  @override
  bool operator ==(Object other) =>
      other is FormatSpan &&
      other.format == format &&
      other.start == start &&
      other.end == end &&
      other.url == url &&
      other.reason == reason &&
      other.isLiteral == isLiteral &&
      other.language == language;

  @override
  int get hashCode =>
      Object.hash(format, start, end, url, reason, isLiteral, language);

  @override
  String toString() =>
      'FormatSpan(${format.name}, $start, $end'
      '${url == null ? '' : ', $url'}${reason == null ? '' : ', $reason'}'
      '${isLiteral ? ', literal' : ''}'
      '${language == null ? '' : ', $language'})';
}

/// An immutable piece of text with its formatting spans.
@immutable
class FormattedText {
  FormattedText(this.text, [Iterable<FormatSpan> spans = const []])
    : spans = List.unmodifiable(_normalize(text.length, spans));

  static final FormattedText empty = FormattedText('');

  final String text;

  /// Non-empty spans, sorted by start, with touching or overlapping spans of
  /// the same style merged.
  final List<FormatSpan> spans;

  bool get hasFormatting => spans.isNotEmpty;

  Iterable<FormatSpan> spansOf(TextFormat format) =>
      spans.where((span) => span.format == format);

  /// Replaces `text[start, start + deletedLength)` with [inserted] and moves
  /// the spans along.
  ///
  /// Inserted text joins a span when it lands strictly inside it, when it
  /// replaces text whose first character was in it, or when it is typed right
  /// at the end of a span whose format [TextFormat.extendsAtEnd].
  FormattedText replaceRange(int start, int deletedLength, String inserted) {
    final oldEnd = start + deletedLength;
    final insertedEnd = start + inserted.length;
    final delta = inserted.length - deletedLength;
    final newText = text.replaceRange(start, oldEnd, inserted);

    int mapStart(FormatSpan span) {
      final s = span.start;
      if (s < start) return s;
      if (s >= oldEnd && !(s == start && deletedLength == 0)) {
        return s + delta;
      }
      if (s == start && deletedLength > 0) return start;
      return insertedEnd;
    }

    int mapEnd(FormatSpan span) {
      final e = span.end;
      if (e < start) return e;
      if (e == start) {
        final extend =
            deletedLength == 0 &&
            span.start < start &&
            span.format.extendsAtEnd;
        return extend ? insertedEnd : e;
      }
      if (e <= oldEnd) return insertedEnd;
      return e + delta;
    }

    final moved = <FormatSpan>[];
    for (final span in spans) {
      final newStart = mapStart(span);
      final newEnd = mapEnd(span);
      if (newStart < newEnd) {
        moved.add(span.copyWith(start: newStart, end: newEnd));
      }
    }
    return FormattedText(newText, moved);
  }

  /// Applies whatever single contiguous edit turns [text] into [newText].
  ///
  /// [cursor] (the caret after the edit) disambiguates edits in repeated
  /// characters, e.g. typing `a` between two `a`s.
  FormattedText applyTextChange(String newText, {int? cursor}) {
    if (newText == text) return this;
    final oldLength = text.length;
    final newLength = newText.length;

    var suffix = 0;
    final maxSuffix = cursor != null && cursor >= 0 && cursor <= newLength
        ? newLength - cursor
        : newLength;
    while (suffix < oldLength &&
        suffix < newLength &&
        suffix < maxSuffix &&
        text.codeUnitAt(oldLength - 1 - suffix) ==
            newText.codeUnitAt(newLength - 1 - suffix)) {
      suffix++;
    }

    var prefix = 0;
    while (prefix < oldLength - suffix &&
        prefix < newLength - suffix &&
        text.codeUnitAt(prefix) == newText.codeUnitAt(prefix)) {
      prefix++;
    }

    return replaceRange(
      prefix,
      oldLength - suffix - prefix,
      newText.substring(prefix, newLength - suffix),
    );
  }

  /// Whether every non-whitespace character in `[start, end)` has [format].
  bool isFormatted(TextFormat format, int start, int end) {
    if (start >= end) return false;
    final ranges = format == TextFormat.quote
        ? quoteBlocks()
        : [
            for (final span in spansOf(format))
              (start: span.start, end: span.end),
          ];
    var position = start;
    for (final range in ranges) {
      if (range.end <= position) continue;
      if (range.start >= end) break;
      if (range.start > position &&
          text.substring(position, range.start).trim().isNotEmpty) {
        return false;
      }
      position = range.end;
      if (position >= end) return true;
    }
    return position > start && text.substring(position, end).trim().isEmpty;
  }

  /// Adds [format] to `[start, end)`, or removes it when the whole range
  /// already has it. Quote toggles whole lines.
  FormattedText toggle(TextFormat format, int start, int end) {
    if (start >= end) return this;
    if (format == TextFormat.quote) {
      final lines = lineRangeOf(start, end);
      if (isFormatted(TextFormat.quote, lines.start, lines.end)) {
        return removeFormats(lines.start, lines.end, {TextFormat.quote});
      }
      return FormattedText(text, [
        ...spans,
        FormatSpan(TextFormat.quote, lines.start, lines.end),
      ]);
    }
    if (isFormatted(format, start, end)) {
      return removeFormats(start, end, {format});
    }
    return FormattedText(text, [...spans, FormatSpan(format, start, end)]);
  }

  /// Makes `[start, end)` link to [url], or unlinks it when [url] is null.
  FormattedText setLink(int start, int end, String? url) {
    if (start >= end) return this;
    final unlinked = removeFormats(start, end, {TextFormat.link});
    if (url == null || url.isEmpty) return unlinked;
    return FormattedText(text, [
      ...unlinked.spans,
      FormatSpan(TextFormat.link, start, end, url: url),
    ]);
  }

  /// Removes [formats] (all when null) from `[start, end)`, splitting spans
  /// that stick out of the range. Quotes are cleared for whole lines.
  FormattedText removeFormats(int start, int end, [Set<TextFormat>? formats]) {
    final result = <FormatSpan>[];
    for (final span in spans) {
      final affected = formats == null || formats.contains(span.format);
      final range = span.format == TextFormat.quote
          ? lineRangeOf(start, end)
          : (start: start, end: end);
      if (!affected || span.end <= range.start || span.start >= range.end) {
        result.add(span);
        continue;
      }
      if (span.start < range.start) {
        result.add(span.copyWith(end: range.start));
      }
      if (span.end > range.end) {
        result.add(span.copyWith(start: range.end));
      }
    }
    return FormattedText(text, result);
  }

  /// The URL of the first link overlapping `[start, end)`.
  String? linkAt(int start, int end) {
    for (final span in spansOf(TextFormat.link)) {
      if (span.start < end && span.end > start ||
          start == end && span.start <= start && span.end > start) {
        return span.url;
      }
    }
    return null;
  }

  /// The full lines touched by `[start, end)`, excluding the line break that
  /// ends the last one.
  ({int start, int end}) lineRangeOf(int start, int end) {
    final lastIncluded = end > start && text.codeUnitAt(end - 1) == 0x0a
        ? end - 1
        : end;
    final lineStart = start == 0 ? 0 : text.lastIndexOf('\n', start - 1) + 1;
    final nextBreak = text.indexOf('\n', lastIncluded);
    final lineEnd = nextBreak < 0 ? text.length : nextBreak;
    return (start: lineStart, end: lineEnd < lineStart ? lineStart : lineEnd);
  }

  /// Quote spans widened to whole lines, merged and sorted.
  List<({int start, int end})> quoteBlocks() {
    final blocks = <({int start, int end})>[];
    for (final span in spansOf(TextFormat.quote)) {
      final lines = lineRangeOf(span.start, span.end);
      if (blocks.isNotEmpty && lines.start <= blocks.last.end + 1) {
        final last = blocks.removeLast();
        blocks.add((
          start: last.start,
          end: lines.end > last.end ? lines.end : last.end,
        ));
      } else {
        blocks.add(lines);
      }
    }
    return blocks;
  }

  /// Like [quoteBlocks], but a quote of another message stays apart from an
  /// own quote on the lines next to it; quotes sharing a line are merged and
  /// only literal when all of them are.
  List<({int start, int end, bool isLiteral})> quoteBlocksByOrigin() {
    final blocks = <({int start, int end, bool isLiteral})>[];
    for (final span in spansOf(TextFormat.quote)) {
      final lines = lineRangeOf(span.start, span.end);
      final last = blocks.lastOrNull;
      if (last != null &&
          (lines.start <= last.end ||
              (lines.start == last.end + 1 &&
                  span.isLiteral == last.isLiteral))) {
        blocks.removeLast();
        blocks.add((
          start: last.start,
          end: lines.end > last.end ? lines.end : last.end,
          isLiteral: last.isLiteral && span.isLiteral,
        ));
      } else {
        blocks.add((
          start: lines.start,
          end: lines.end,
          isLiteral: span.isLiteral,
        ));
      }
    }
    return blocks;
  }

  /// The text without leading and trailing whitespace, spans shifted along.
  FormattedText trimmed() {
    final trimmedStart = text.length - text.trimLeft().length;
    final trimmedText = text.trim();
    if (trimmedStart == 0 && trimmedText.length == text.length) return this;
    final trimmedEnd = trimmedStart + trimmedText.length;
    return FormattedText(trimmedText, [
      for (final span in spans)
        span.copyWith(
          start: (span.start.clamp(trimmedStart, trimmedEnd)) - trimmedStart,
          end: (span.end.clamp(trimmedStart, trimmedEnd)) - trimmedStart,
        ),
    ]);
  }

  @override
  bool operator ==(Object other) =>
      other is FormattedText &&
      other.text == text &&
      _listEquals(other.spans, spans);

  @override
  int get hashCode => Object.hash(text, Object.hashAll(spans));

  @override
  String toString() => 'FormattedText(${Uri.encodeComponent(text)}, $spans)';

  static List<FormatSpan> _normalize(int length, Iterable<FormatSpan> spans) {
    final clamped = [
      for (final span in spans)
        span.copyWith(
          start: span.start.clamp(0, length),
          end: span.end.clamp(0, length),
        ),
    ].where((span) => !span.isEmpty).toList();
    clamped.sort((a, b) {
      final byFormat = a.format.index.compareTo(b.format.index);
      if (byFormat != 0) return byFormat;
      return a.start.compareTo(b.start);
    });

    final merged = <FormatSpan>[];
    for (final span in clamped) {
      final mergeIndex = merged.lastIndexWhere(
        (other) => other.format == span.format,
      );
      if (mergeIndex >= 0) {
        final previous = merged[mergeIndex];
        if (previous.end >= span.start) {
          if (previous.hasSameStyle(span)) {
            merged[mergeIndex] = previous.copyWith(
              end: span.end > previous.end ? span.end : previous.end,
            );
            continue;
          }
          // Two different links overlap: the later one wins its own range.
          merged[mergeIndex] = previous.copyWith(end: span.start);
          if (merged[mergeIndex].isEmpty) merged.removeAt(mergeIndex);
          if (previous.end > span.end) {
            merged.add(span);
            merged.add(previous.copyWith(start: span.end));
            continue;
          }
        }
      }
      merged.add(span);
    }
    merged.sort((a, b) {
      final byStart = a.start.compareTo(b.start);
      if (byStart != 0) return byStart;
      return a.format.index.compareTo(b.format.index);
    });
    return merged;
  }

  static bool _listEquals(List<FormatSpan> a, List<FormatSpan> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
