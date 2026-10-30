/// Unicode emoji character properties (UTS #51), looked up from the table
/// generated out of the official emoji-data.txt and
/// emoji-variation-sequences.txt.
library;

part 'emoji_data.g.dart';

/// The version of the emoji data files the table was generated from.
const emojiDataVersion = _emojiDataVersion;

/// Bits of an [emojiProperties] mask: one per emoji-data.txt property, and
/// one per style of variation sequence that emoji-variation-sequences.txt
/// lists for the character.
abstract final class EmojiProperty {
  static const emoji = 1 << 0;
  static const emojiPresentation = 1 << 1;
  static const emojiModifier = 1 << 2;
  static const emojiModifierBase = 1 << 3;
  static const emojiComponent = 1 << 4;
  static const extendedPictographic = 1 << 5;

  /// The character followed by U+FE0F is a valid emoji presentation
  /// sequence.
  static const emojiVariationSequence = 1 << 6;

  /// The character followed by U+FE0E is a valid text presentation sequence.
  static const textVariationSequence = 1 << 7;
}

/// The [EmojiProperty] bits of [codePoint], or 0 when it has none.
int emojiProperties(int codePoint) {
  var low = 0;
  var high = _emojiRanges.length ~/ 3 - 1;
  while (low <= high) {
    final mid = (low + high) >> 1;
    final index = mid * 3;
    if (codePoint < _emojiRanges[index]) {
      high = mid - 1;
    } else if (codePoint > _emojiRanges[index + 1]) {
      low = mid + 1;
    } else {
      return _emojiRanges[index + 2];
    }
  }
  return 0;
}

bool hasEmojiProperty(int codePoint, int property) =>
    emojiProperties(codePoint) & property != 0;
