import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

bool _isRegionalIndicator(int codePoint) =>
    codePoint >= 0x1F1E6 && codePoint <= 0x1F1FF;

bool _isTag(int codePoint) => codePoint >= 0xE0020 && codePoint <= 0xE007F;

const _groupNames = {
  'Smileys & Emotion': EmojiGroup.smileysAndEmotion,
  'People & Body': EmojiGroup.peopleAndBody,
  'Animals & Nature': EmojiGroup.animalsAndNature,
  'Food & Drink': EmojiGroup.foodAndDrink,
  'Travel & Places': EmojiGroup.travelAndPlaces,
  'Activities': EmojiGroup.activities,
  'Objects': EmojiGroup.objects,
  'Symbols': EmojiGroup.symbols,
};

const _nonCountryFlags = [
  '🏁',
  '🚩',
  '🎌',
  '🏴',
  '🏳️',
  '🏳️‍🌈',
  '🏳️‍⚧️',
  '🏴‍☠️',
];

typedef _TestEmoji = ({String emoji, double version, bool isVariant});

/// The fully-qualified emoji of each group of emoji-test.txt in file order.
Map<String, List<_TestEmoji>> _emojiTestGroups() {
  final groups = <String, List<_TestEmoji>>{};
  String? group;
  for (final line in File('tool/unicode/emoji-test.txt').readAsLinesSync()) {
    if (line.startsWith('# group: ')) {
      group = line.substring('# group: '.length);
      groups[group] = [];
      continue;
    }
    final match = RegExp(
      r'^([0-9A-F ]+?)\s*; fully-qualified\s+# \S+ E(\d+\.\d+) ',
    ).firstMatch(line);
    if (match == null) {
      continue;
    }
    final codePoints = match
        .group(1)!
        .split(' ')
        .map((hex) => int.parse(hex, radix: 16));
    groups[group]!.add((
      emoji: String.fromCharCodes(codePoints),
      version: double.parse(match.group(2)!),
      isVariant: codePoints.any((c) => c >= 0x1F3FB && c <= 0x1F3FF),
    ));
  }
  return groups;
}

Set<String> _pickerEmoji() => {
  for (final group in EmojiGroup.values)
    for (final entry in EmojiCatalog.group(group)) ...[
      entry.emoji,
      ...entry.skinToneVariants,
    ],
};

void main() {
  test('catalog is generated from emoji-test 18.0 and CLDR 49', () {
    expect(emojiTestVersion, '18.0');
    expect(emojiAnnotationsVersion, '49.0.0');
  });

  test('groups and order follow emoji-test.txt', () {
    final official = _emojiTestGroups();
    expect(official.keys, [
      'Smileys & Emotion',
      'People & Body',
      'Component',
      'Animals & Nature',
      'Food & Drink',
      'Travel & Places',
      'Activities',
      'Objects',
      'Symbols',
      'Flags',
    ]);
    for (final MapEntry(key: name, value: group) in _groupNames.entries) {
      final picker = [for (final e in EmojiCatalog.group(group)) e.emoji];
      final expected = [
        for (final e in official[name]!)
          if (!e.isVariant && e.version <= maxPickerEmojiVersion) e.emoji,
      ];
      expect(picker, expected, reason: name);
    }
  });

  test('the picker has no flags of any kind', () {
    final picker = _pickerEmoji();
    final flags = [for (final e in _emojiTestGroups()['Flags']!) e.emoji];
    expect(flags, containsAll(_nonCountryFlags));
    expect(picker.intersection(flags.toSet()), isEmpty);
    for (final emoji in picker) {
      expect(emoji.runes.any(_isRegionalIndicator), isFalse, reason: emoji);
      expect(emoji.runes.any(_isTag), isFalse, reason: emoji);
    }
  });

  test('emoji newer than the picker version are left out', () {
    expect(maxPickerEmojiVersion, 17.0);
    final newer = [
      for (final emojis in _emojiTestGroups().values)
        for (final e in emojis)
          if (e.version > maxPickerEmojiVersion) e,
    ];
    expect(newer.where((e) => !e.isVariant), hasLength(9));
    expect(
      _pickerEmoji().intersection({for (final e in newer) e.emoji}),
      isEmpty,
    );
    for (final e in newer) {
      expect(EmojiCatalog.qualify(e.emoji), e.emoji);
      expect(EmojiCatalog.annotation(e.emoji, chinese: true), isNotNull);
    }
    expect(EmojiCatalog.search('🫝'), isEmpty);
  });

  test('flags are still recognized as emoji with names', () {
    for (final flag in _nonCountryFlags) {
      expect(EmojiCatalog.qualify(flag), flag);
      expect(EmojiCatalog.annotation(flag, chinese: false), isNotNull);
    }
    expect(EmojiCatalog.qualify('🇨🇳'), '🇨🇳');
    const scotland = '🏴\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}';
    expect(EmojiCatalog.qualify(scotland), scotland);
    expect(
      EmojiCatalog.annotation('🇨🇳', chinese: false)?.name,
      'flag: China',
    );
    expect(EmojiCatalog.annotation('🇨🇳', chinese: true)?.name, '旗: 中国');
  });

  test('skin tone variants are listed under their base emoji', () {
    CatalogEmoji find(String emoji) =>
        EmojiCatalog.group(EmojiGroup.peopleAndBody)
            .firstWhere((entry) => entry.emoji == emoji);

    expect(find('👋').skinToneVariants, [
      '👋🏻',
      '👋🏼',
      '👋🏽',
      '👋🏾',
      '👋🏿',
    ]);
    expect(find('🖐️').skinToneVariants.first, '🖐🏻');
    final handshake = find('🤝').skinToneVariants;
    expect(handshake, hasLength(25));
    expect(handshake, contains('🫱🏻‍🫲🏿'));
    // The two-tone forms are named after 👯, which comes before 👯‍♀️.
    expect(find('👯').skinToneVariants, contains('🧑🏻‍🐰‍🧑🏼'));
    expect(find('👯‍♀️').skinToneVariants, isNot(contains('🧑🏻‍🐰‍🧑🏼')));

    final variants = [
      for (final group in EmojiGroup.values)
        for (final entry in EmojiCatalog.group(group))
          ...entry.skinToneVariants,
    ];
    final bases = {
      for (final group in EmojiGroup.values)
        for (final entry in EmojiCatalog.group(group)) entry.emoji,
    };
    expect(variants.where(bases.contains), isEmpty);
  });

  group('skin tones', () {
    test('apply to single people and to every person in a group', () {
      CatalogEmoji entry(String emoji) => EmojiCatalog.entry(emoji)!;

      expect(entry('👍').withSkinTone(EmojiSkinTone.none), '👍');
      expect(entry('👍').withSkinTone(EmojiSkinTone.medium), '👍🏽');
      expect(entry('🖐️').withSkinTone(EmojiSkinTone.dark), '🖐🏿');
      expect(entry('🤝').withSkinTone(EmojiSkinTone.light), '🤝🏻');
      expect(entry('👫').withSkinTone(EmojiSkinTone.mediumDark), '👫🏾');
      expect(
        entry('🧑‍🤝‍🧑').withSkinTone(EmojiSkinTone.mediumLight),
        '🧑🏼‍🤝‍🧑🏼',
      );
      expect(entry('😀').withSkinTone(EmojiSkinTone.dark), '😀');
    });

    test('keep the default yellow without a same-tone variant', () {
      const entry = CatalogEmoji('🧑‍🤝‍🧑', ['🧑🏻‍🤝‍🧑🏼']);
      expect(entry.withSkinTone(EmojiSkinTone.light), '🧑‍🤝‍🧑');
    });

    test('are persisted by id', () {
      for (final tone in EmojiSkinTone.values) {
        expect(EmojiSkinTone.byId(tone.id), tone);
      }
      expect(EmojiSkinTone.byId('purple'), EmojiSkinTone.none);
      expect(EmojiSkinTone.byId(null), EmojiSkinTone.none);
    });

    test('entry finds picker emoji only', () {
      expect(EmojiCatalog.entry('👍')?.hasSkinToneVariants, isTrue);
      expect(EmojiCatalog.entry('👍🏽'), isNull);
      expect(EmojiCatalog.entry('🇨🇳'), isNull);
    });
  });

  group('qualify', () {
    test('adds the emoji presentation selector that input may lack', () {
      expect(EmojiCatalog.qualify('❤'), '❤️');
      expect(EmojiCatalog.qualify('❤️'), '❤️');
      expect(EmojiCatalog.qualify('🏳‍🌈'), '🏳️‍🌈');
    });

    test('rejects components, text and partial sequences', () {
      expect(EmojiCatalog.qualify('🏻'), isNull);
      expect(EmojiCatalog.qualify('🦰'), isNull);
      expect(EmojiCatalog.qualify('a'), isNull);
      expect(EmojiCatalog.qualify('1'), isNull);
      expect(EmojiCatalog.qualify('🇨'), isNull);
      expect(EmojiCatalog.qualify('😀😀'), isNull);
    });

    test('variants share the names of their base emoji', () {
      expect(
        EmojiCatalog.annotation('👍🏽', chinese: false)?.name,
        EmojiCatalog.annotation('👍', chinese: false)?.name,
      );
    });
  });

  group('search', () {
    List<String> search(String query) => [
      for (final entry in EmojiCatalog.search(query)) entry.emoji,
    ];

    test('finds emoji by English name and keyword', () {
      expect(search('grinning face').first, '😀');
      expect(search('thumbs up').first, '👍');
      expect(search('Rainbow'), contains('🌈'));
      expect(search('lol'), contains('😂'));
    });

    test('finds emoji by Chinese name and keyword', () {
      expect(search('笑脸'), contains('😀'));
      expect(search('红心'), contains('❤️'));
      expect(search('彩虹'), contains('🌈'));
    });

    test('ranks exact names before partial matches', () {
      final results = search('cat');
      expect(results.first, '🐈');
      expect(results, contains('😺'));
    });

    test('finds a typed emoji, with skin tone or not, but no flags', () {
      expect(search('😀'), ['😀']);
      expect(search('👍🏽'), ['👍']);
      expect(search('flag'), isNot(contains('🇨🇳')));
      expect(search('flag'), isNot(contains('🏁')));
      expect(search('彩虹'), isNot(contains('🏳️‍🌈')));
      expect(search('china'), isNot(contains('🇨🇳')));
    });

    test('an empty query finds nothing', () {
      expect(search('  '), isEmpty);
    });
  });

  test('splitEmojiInput qualifies each grapheme cluster', () {
    expect(splitEmojiInput('🇨🇳 a❤'), [
      ('🇨🇳', '🇨🇳'),
      ('a', null),
      ('❤', '❤️'),
    ]);
  });
}
