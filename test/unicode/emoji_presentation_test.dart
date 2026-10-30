import 'package:characters/characters.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/unicode/emoji_presentation.dart';
import 'package:meteor/unicode/emoji_properties.dart';

List<String> _substrings(String text, List<TextOffsets> ranges) => [
  for (final range in ranges) text.substring(range.start, range.end),
];

void main() {
  test('emoji data is from Unicode 18', () {
    expect(emojiDataVersion, '18.0.0');
  });

  test('variation sequences come from emoji-variation-sequences.txt', () {
    const variationBits =
        EmojiProperty.emojiVariationSequence |
        EmojiProperty.textVariationSequence;
    expect(emojiProperties(0x2764) & variationBits, variationBits);
    expect(emojiProperties(0x31) & variationBits, variationBits);
    expect(emojiProperties(0x1F600) & variationBits, 0);
    expect(emojiProperties(0x1F44D) & variationBits, variationBits);
  });

  group('emojiPresentationRanges and emojiFontRanges', () {
    // Name, grapheme cluster, its parts with emoji presentation, and its parts
    // that need the emoji font.
    final cases = <(String, String, List<String>, List<String>)>[
      ('heart', '❤', [], []),
      ('heart with VS16', '❤\uFE0F', ['❤\uFE0F'], ['❤\uFE0F']),
      ('heart with VS15', '❤\uFE0E', [], []),
      ('smiling face with VS16', '☺\uFE0F', ['☺\uFE0F'], ['☺\uFE0F']),
      (
        'victory hand with skin tone',
        '✌\u{1F3FD}',
        ['✌\u{1F3FD}'],
        ['✌\u{1F3FD}'],
      ),
      ('keycap one', '1\uFE0F\u20E3', ['1\uFE0F\u20E3'], ['1\uFE0F\u20E3']),
      ('keycap without VS16', '1\u20E3', [], []),
      ('keycap on copyright', '©\u20E3', [], []),
      (
        'keycap on copyright with VS16',
        '©\uFE0F\u20E3',
        ['©\uFE0F\u20E3'],
        ['©\uFE0F\u20E3'],
      ),
      ('flag of China', '\u{1F1E8}\u{1F1F3}', ['\u{1F1E8}\u{1F1F3}'], []),
      (
        'flag of Scotland',
        '\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}',
        ['\u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}'],
        [],
      ),
      ('tag sequence without CANCEL TAG', '❤\u{E0067}\u{E0062}', [], []),
      (
        'tag sequence on a text default emoji',
        '❤\u{E0067}\u{E007F}',
        ['❤\u{E0067}\u{E007F}'],
        ['❤\u{E0067}\u{E007F}'],
      ),
      (
        'family ZWJ sequence',
        '\u{1F468}\u200D\u{1F469}\u200D\u{1F467}',
        ['\u{1F468}\u200D\u{1F469}\u200D\u{1F467}'],
        [],
      ),
      (
        'ZWJ sequence with a text default element',
        '\u{1F469}\u200D❤\u200D\u{1F468}',
        ['\u{1F469}\u200D❤\u200D\u{1F468}'],
        [],
      ),
      (
        'heart on fire',
        '❤\uFE0F\u200D\u{1F525}',
        ['❤\uFE0F\u200D\u{1F525}'],
        ['❤\uFE0F\u200D\u{1F525}'],
      ),
      ('heart and a trailing ZWJ', '❤\u200D', [], []),
      (
        'heart with VS16 and a trailing ZWJ',
        '❤\uFE0F\u200D',
        ['❤\uFE0F'],
        ['❤\uFE0F'],
      ),
      (
        'ZWJ sequence broken by VS15',
        '❤\uFE0F\u200D☺\uFE0E',
        ['❤\uFE0F'],
        ['❤\uFE0F'],
      ),
      (
        'emoji and a trailing ZWJ',
        '\u{1F600}\u200D',
        ['\u{1F600}'],
        [],
      ),
      ('VS16 after a combining mark', '❤\u0301\uFE0F', [], []),
      (
        'VS16 on a non variation base',
        '\u{1F600}\uFE0F',
        ['\u{1F600}\uFE0F'],
        ['\u{1F600}\uFE0F'],
      ),
      (
        'VS15 on a non variation base',
        '\u{1F600}\uFE0E',
        ['\u{1F600}\uFE0E'],
        [],
      ),
      ('VS16 on a letter', 'a\uFE0F', [], []),
      ('grinning face', '\u{1F600}', ['\u{1F600}'], []),
      ('P button', '\u{1F17F}', [], []),
      (
        'P button with VS16',
        '\u{1F17F}\uFE0F',
        ['\u{1F17F}\uFE0F'],
        ['\u{1F17F}\uFE0F'],
      ),
      ('watch', '⌚', ['⌚'], ['⌚']),
      ('copyright', '©', [], []),
      ('trade mark', '™', [], []),
      ('Han character', '汉', [], []),
      ('digit', '7', [], []),
      ('digit with VS16', '7\uFE0F', ['7\uFE0F'], ['7\uFE0F']),
      ('letter', 'a', [], []),
    ];
    for (final (name, cluster, emoji, font) in cases) {
      test(name, () {
        expect(cluster.characters, hasLength(1));
        expect(
          _substrings(cluster, emojiPresentationRanges(cluster)),
          emoji,
          reason: 'emoji presentation',
        );
        expect(
          _substrings(cluster, emojiFontRanges(cluster)),
          font,
          reason: 'emoji font',
        );
      });
    }
  });

  group('emojiFontRanges', () {
    test('is empty for plain text', () {
      expect(emojiFontRanges('Hello 你好 12:30 © ™ #1'), isEmpty);
    });

    test('merges adjacent emoji and keeps them apart from text', () {
      const text = 'a❤\uFE0F☺\uFE0F b ✌\uFE0F';
      expect(emojiFontRanges(text), [(start: 1, end: 5), (start: 8, end: 10)]);
    });

    test('leaves flags and other supplementary emoji to font fallback', () {
      expect(emojiFontRanges('\u{1F1E8}\u{1F1F3} \u{1F600}'), isEmpty);
    });

    test('joins supplementary emoji next to an emoji that needs the font', () {
      expect(emojiFontRanges('ok \u{1F44D}❤\uFE0F\u{1F1E8}\u{1F1F3}!'), [
        (start: 3, end: 11),
      ]);
    });

    test('keeps the parts of a broken ZWJ sequence apart', () {
      const text = '❤\uFE0F\u200D☺\uFE0E\u200D⌚';
      expect(text.characters.length, 1);
      expect(emojiFontRanges(text), [(start: 0, end: 2), (start: 6, end: 7)]);
    });
  });
}
