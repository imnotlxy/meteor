/// Emoji presentation of grapheme clusters per UTS #51, and the text ranges
/// that need an explicit emoji font.
library;

import 'package:characters/characters.dart';
import 'package:meteor/unicode/emoji_properties.dart';

const _textPresentationSelector = 0xFE0E;
const _emojiPresentationSelector = 0xFE0F;
const _zeroWidthJoiner = 0x200D;
const _combiningEnclosingKeycap = 0x20E3;
const _tagSpecStart = 0xE0020;
const _tagSpecEnd = 0xE007E;
const _cancelTag = 0xE007F;

/// A UTF-16 range of a string; [end] is exclusive.
typedef TextOffsets = ({int start, int end});

bool _isRegionalIndicator(int codePoint) =>
    codePoint >= 0x1F1E6 && codePoint <= 0x1F1FF;

bool _isKeycapBase(int codePoint) =>
    codePoint == 0x23 ||
    codePoint == 0x2A ||
    codePoint >= 0x30 && codePoint <= 0x39;

bool _isTagSpec(int codePoint) =>
    codePoint >= _tagSpecStart && codePoint <= _tagSpecEnd;

/// Whether [codePoints] is a complete emoji ZWJ element (UTS #51 ED-15a): an
/// emoji core sequence or an emoji tag sequence.
bool _isEmojiZwjElement(List<int> codePoints) {
  if (codePoints.isEmpty) {
    return false;
  }
  final base = codePoints.first;
  final properties = emojiProperties(base);
  if (properties & EmojiProperty.emoji == 0) {
    return false;
  }
  if (codePoints.length == 1) {
    return true;
  }
  final second = codePoints[1];
  if (codePoints.length == 2 &&
      _isRegionalIndicator(base) &&
      _isRegionalIndicator(second)) {
    return true;
  }
  if (codePoints.length == 3 &&
      _isKeycapBase(base) &&
      second == _emojiPresentationSelector &&
      codePoints[2] == _combiningEnclosingKeycap) {
    return true;
  }
  final isPresentationSequence =
      second == _emojiPresentationSelector &&
      properties & EmojiProperty.emojiVariationSequence != 0;
  final isModifierSequence =
      properties & EmojiProperty.emojiModifierBase != 0 &&
      hasEmojiProperty(second, EmojiProperty.emojiModifier);
  if (!isPresentationSequence && !isModifierSequence) {
    return _isTagSequence(codePoints, tagSpecStart: 1);
  }
  return codePoints.length == 2 || _isTagSequence(codePoints, tagSpecStart: 2);
}

/// Whether [codePoints] from [tagSpecStart] on is a tag spec followed by
/// CANCEL TAG (UTS #51 ED-14a).
bool _isTagSequence(List<int> codePoints, {required int tagSpecStart}) {
  final tagEnd = codePoints.length - 1;
  if (tagEnd <= tagSpecStart || codePoints[tagEnd] != _cancelTag) {
    return false;
  }
  for (var i = tagSpecStart; i < tagEnd; i++) {
    if (!_isTagSpec(codePoints[i])) {
      return false;
    }
  }
  return true;
}

/// Whether [codePoints], a ZWJ element or a grapheme cluster without ZWJ, is
/// displayed as an emoji.
///
/// Emoji sequences have emoji presentation, and a selector only counts when
/// it directly follows its base and forms a variation sequence listed in
/// emoji-variation-sequences.txt. Anything else, such as a broken keycap or
/// a tag sequence without CANCEL TAG, keeps the default presentation of its
/// base.
bool _hasEmojiPresentation(List<int> codePoints) {
  if (codePoints.isEmpty) {
    return false;
  }
  final properties = emojiProperties(codePoints.first);
  if (properties & EmojiProperty.emoji == 0) {
    return false;
  }
  final selector = codePoints.length > 1 ? codePoints[1] : null;
  if (selector == _textPresentationSelector &&
      properties & EmojiProperty.textVariationSequence != 0) {
    return false;
  }
  if (selector == _emojiPresentationSelector &&
      properties & EmojiProperty.emojiVariationSequence != 0) {
    return true;
  }
  if (codePoints.length > 1 && _isEmojiZwjElement(codePoints)) {
    return true;
  }
  return properties & EmojiProperty.emojiPresentation != 0;
}

/// The UTF-16 ranges of the grapheme [cluster] that are displayed as emoji
/// rather than as text, following the presentation rules of UTS #51.
///
/// A complete emoji ZWJ sequence is one emoji. A ZWJ sequence broken by an
/// element that is not an emoji, such as one with a text presentation
/// selector, is displayed as its separate elements (UTS #51 §2.7.1), so each
/// element gets its own presentation and the joiners stay text.
List<TextOffsets> emojiPresentationRanges(String cluster) {
  final elements = <({List<int> codePoints, int start, int end})>[];
  var codePoints = <int>[];
  var start = 0;
  var offset = 0;
  for (final codePoint in cluster.runes) {
    if (codePoint == _zeroWidthJoiner) {
      elements.add((codePoints: codePoints, start: start, end: offset));
      codePoints = [];
      start = offset + 1;
    } else {
      codePoints.add(codePoint);
    }
    offset += codePoint > 0xFFFF ? 2 : 1;
  }
  elements.add((codePoints: codePoints, start: start, end: offset));

  if (elements.length > 1 &&
      elements.every((element) => _isEmojiZwjElement(element.codePoints))) {
    return [(start: 0, end: cluster.length)];
  }
  return [
    for (final element in elements)
      if (_hasEmojiPresentation(element.codePoints))
        (start: element.start, end: element.end),
  ];
}

/// Whether [emoji], text displayed as one emoji, needs the emoji font set
/// explicitly to render in color.
///
/// Font fallback picks a font per character and ignores U+FE0F, so a text
/// font with a black and white U+2764 wins over the emoji font for "❤️".
/// Emoji outside the Basic Multilingual Plane are left to the theme's font
/// fallback: text fonts rarely have them, and every extra span makes the
/// paragraph layout slower. This is the only place that policy lives.
bool needsEmojiFont(String emoji) =>
    emoji.runes.first <= 0xFFFF ||
    emoji.runes.contains(_emojiPresentationSelector);

/// Cheap check that skips the grapheme segmentation for text without any
/// character that can start an emoji. Keycap bases below U+00A9 only form
/// emoji with U+FE0F.
bool _mayHaveEmoji(String text) {
  for (final codePoint in text.runes) {
    if (codePoint >= 0xA9 && hasEmojiProperty(codePoint, EmojiProperty.emoji) ||
        codePoint == _emojiPresentationSelector) {
      return true;
    }
  }
  return false;
}

/// The UTF-16 ranges of [text] that need the emoji font.
///
/// Each range is a run of adjacent emoji holding at least one
/// [needsEmojiFont] emoji; its other emoji join it so the run stays one span.
List<TextOffsets> emojiFontRanges(String text) {
  if (!_mayHaveEmoji(text)) {
    return const [];
  }
  final ranges = <TextOffsets>[];
  int? runStart;
  var runEnd = 0;
  var runNeedsFont = false;
  void endRun() {
    if (runStart != null && runNeedsFont) {
      ranges.add((start: runStart!, end: runEnd));
    }
    runStart = null;
    runNeedsFont = false;
  }

  var offset = 0;
  for (final cluster in text.characters) {
    for (final emoji in emojiPresentationRanges(cluster)) {
      final start = offset + emoji.start;
      if (start != runEnd) {
        endRun();
      }
      runStart ??= start;
      runEnd = offset + emoji.end;
      runNeedsFont |= needsEmojiFont(cluster.substring(emoji.start, emoji.end));
    }
    offset += cluster.length;
  }
  endRun();
  return ranges;
}
