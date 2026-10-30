/// Puts emoji that text fonts may draw in black and white on spans with the
/// color emoji font.
library;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/unicode/emoji_presentation.dart';

/// Returns [span] with each run of [needsEmojiFont] emoji in its own span
/// using [emojiFamily]. The text and its offsets are unchanged, so carets,
/// selections and hit testing keep working on the result.
///
/// Emoji are found in the plain text of the whole tree, because formatting
/// may split one emoji across spans, as in `<b>❤</b>` followed by U+FE0F.
/// Every piece of such an emoji gets the emoji font.
InlineSpan withEmojiFont(InlineSpan span, String emojiFamily) {
  final ranges = emojiFontRanges(
    span.toPlainText(includeSemanticsLabels: false),
  );
  if (ranges.isEmpty) {
    return span;
  }
  return _EmojiFontSplitter(
    ranges,
    TextStyle(fontFamily: emojiFamily),
  ).split(span);
}

/// Splits the text spans of a tree at [ranges], offsets into the tree's
/// plain text, walking it in plain text order.
class _EmojiFontSplitter {
  _EmojiFontSplitter(this.ranges, this.emojiStyle);

  final List<TextOffsets> ranges;
  final TextStyle emojiStyle;
  var _offset = 0;
  var _rangeIndex = 0;

  InlineSpan split(InlineSpan span) {
    if (span is! TextSpan) {
      _offset += 1;
      return span;
    }
    final text = span.text;
    final pieces = text == null ? null : _splitText(span, text);
    final children = span.children;
    var childrenChanged = false;
    final newChildren = children?.map((child) {
      final newChild = split(child);
      childrenChanged |= !identical(newChild, child);
      return newChild;
    }).toList();
    if (pieces == null && !childrenChanged) {
      return span;
    }
    if (pieces == null) {
      return TextSpan(
        text: text,
        style: span.style,
        recognizer: span.recognizer,
        mouseCursor: span.mouseCursor,
        onEnter: span.onEnter,
        onExit: span.onExit,
        semanticsLabel: span.semanticsLabel,
        locale: span.locale,
        spellOut: span.spellOut,
        children: newChildren,
      );
    }
    return TextSpan(style: span.style, children: [...pieces, ...?newChildren]);
  }

  /// The pieces of [text], the own text of [span], or `null` when none of it
  /// needs the emoji font. Spans with a semantics label stay whole so the
  /// label is not repeated per piece.
  List<InlineSpan>? _splitText(TextSpan span, String text) {
    final start = _offset;
    final end = start + text.length;
    _offset = end;
    while (_rangeIndex < ranges.length && ranges[_rangeIndex].end <= start) {
      _rangeIndex++;
    }
    if (span.semanticsLabel != null ||
        _rangeIndex == ranges.length ||
        ranges[_rangeIndex].start >= end) {
      return null;
    }

    TextSpan piece(int pieceStart, int pieceEnd, {TextStyle? style}) =>
        TextSpan(
          text: text.substring(pieceStart - start, pieceEnd - start),
          style: style,
          recognizer: span.recognizer,
          mouseCursor: span.mouseCursor,
          onEnter: span.onEnter,
          onExit: span.onExit,
          locale: span.locale,
          spellOut: span.spellOut,
        );

    final pieces = <InlineSpan>[];
    var cursor = start;
    for (var i = _rangeIndex; i < ranges.length; i++) {
      final range = ranges[i];
      if (range.start >= end) {
        break;
      }
      final emojiStart = range.start < start ? start : range.start;
      final emojiEnd = range.end > end ? end : range.end;
      if (emojiStart > cursor) {
        pieces.add(piece(cursor, emojiStart));
      }
      pieces.add(piece(emojiStart, emojiEnd, style: emojiStyle));
      cursor = emojiEnd;
    }
    if (cursor < end) {
      pieces.add(piece(cursor, end));
    }
    return pieces;
  }
}

/// [Text] for short strings that may hold emoji, such as room previews and
/// reactions, with the emoji font applied like message bodies.
class EmojiText extends StatelessWidget {
  const EmojiText(
    this.data, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
    this.textAlign,
    this.softWrap,
  });

  final String data;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;
  final TextAlign? textAlign;
  final bool? softWrap;

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      withEmojiFont(TextSpan(text: data), AppFonts.of(context).emoji),
      style: style,
      maxLines: maxLines,
      overflow: overflow,
      textAlign: textAlign,
      softWrap: softWrap,
    );
  }
}
