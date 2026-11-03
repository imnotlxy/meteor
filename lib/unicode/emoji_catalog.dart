/// The emoji of the picker, in the groups and order of the official
/// emoji-test.txt, with their English and Chinese CLDR names and keywords.
///
/// Flags and emoji newer than [maxPickerEmojiVersion] are not in the picker,
/// but they are still recognized as emoji and have names, so users can keep
/// them as their own emoji.
library;

import 'package:characters/characters.dart';

part 'emoji_catalog.g.dart';

/// The emoji-test.txt version the catalog was generated from.
const emojiTestVersion = _emojiTestVersion;

/// The CLDR release of the names and keywords.
const emojiAnnotationsVersion = _cldrVersion;

/// The newest emoji version in the picker, set in the generator.
const maxPickerEmojiVersion = _maxPickerEmojiVersion;

/// The emoji-test.txt groups shown in the picker, in file order. Component
/// and Flags are left out.
enum EmojiGroup {
  smileysAndEmotion,
  peopleAndBody,
  animalsAndNature,
  foodAndDrink,
  travelAndPlaces,
  activities,
  objects,
  symbols,
}

/// A picker emoji and, for emoji that take skin tones, its toned variants in
/// emoji-test.txt order.
class CatalogEmoji {
  const CatalogEmoji(this.emoji, [this.skinToneVariants = const []]);

  final String emoji;
  final List<String> skinToneVariants;

  bool get hasSkinToneVariants => skinToneVariants.isNotEmpty;

  /// The variant of [tone], which for emoji of several people is the one
  /// with every person in it; [emoji] itself when there is no such variant.
  String withSkinTone(EmojiSkinTone tone) {
    final modifier = tone.modifier;
    if (modifier == null) {
      return emoji;
    }
    for (final variant in skinToneVariants) {
      final tones = variant.runes.where(_isSkinToneModifier);
      if (tones.every((codePoint) => codePoint == modifier)) {
        return variant;
      }
    }
    return emoji;
  }
}

/// The skin tone applied to picker emoji that take one, as the Fitzpatrick
/// modifiers of UTS #51.
enum EmojiSkinTone {
  none('none', null),
  light('light', 0x1F3FB),
  mediumLight('mediumLight', 0x1F3FC),
  medium('medium', 0x1F3FD),
  mediumDark('mediumDark', 0x1F3FE),
  dark('dark', 0x1F3FF);

  const EmojiSkinTone(this.id, this.modifier);

  /// The value persisted in the settings file.
  final String id;

  /// The modifier code point; `null` keeps the default yellow.
  final int? modifier;
}

bool _isSkinToneModifier(int codePoint) =>
    codePoint >= 0x1F3FB && codePoint <= 0x1F3FF;

/// The CLDR name and keywords of an emoji in one language.
class EmojiAnnotation {
  const EmojiAnnotation(this.name, this.keywords);

  final String name;
  final List<String> keywords;
}

/// Looks up the generated catalog, which is parsed on first use.
abstract final class EmojiCatalog {
  static final Map<EmojiGroup, List<CatalogEmoji>> _groups = {
    for (final MapEntry(key: group, value: lines) in _groupEmoji.entries)
      group: [
        for (final line in lines.split('\n'))
          if (line.isNotEmpty)
            switch (line.split(' ')) {
              [final emoji, ...final variants] => CatalogEmoji(emoji, variants),
              _ => throw StateError('Empty catalog line'),
            },
      ],
  };

  static final Map<String, EmojiAnnotation> _english = _parseAnnotations(
    _annotationsEn,
  );
  static final Map<String, EmojiAnnotation> _chinese = _parseAnnotations(
    _annotationsZh,
  );

  /// Picker emoji by their own text.
  static final Map<String, CatalogEmoji> _entries = {
    for (final emojis in _groups.values)
      for (final entry in emojis) entry.emoji: entry,
  };

  /// Skin tone variants by their own text, pointing at the emoji whose
  /// annotations they share.
  static final Map<String, String> _variantBases = {
    for (final emojis in _groups.values)
      for (final entry in emojis)
        for (final variant in entry.skinToneVariants) variant: entry.emoji,
  };

  /// Every fully-qualified emoji the catalog knows, keyed by its text without
  /// U+FE0F, so input missing a selector still finds its emoji.
  static final Map<String, String> _qualified = {
    for (final emojis in _groups.values)
      for (final entry in emojis)
        for (final emoji in [entry.emoji, ...entry.skinToneVariants])
          _withoutEmojiSelectors(emoji): emoji,
    for (final emoji in _unlistedEmoji.split(' '))
      _withoutEmojiSelectors(emoji): emoji,
  };

  static List<CatalogEmoji> group(EmojiGroup group) => _groups[group]!;

  /// Every picker emoji in picker order.
  static Iterable<CatalogEmoji> get all =>
      _groups.values.expand((emojis) => emojis);

  /// The picker emoji without skin tone that [emoji], a [qualify]-ed emoji,
  /// is or is a variant of.
  static String baseOf(String emoji) => _variantBases[emoji] ?? emoji;

  /// The picker entry of [emoji], a [qualify]-ed emoji without skin tones;
  /// `null` for skin tone variants and emoji not in the picker.
  static CatalogEmoji? entry(String emoji) => _entries[emoji];

  /// The fully-qualified form of [text] if it is a single emoji that
  /// emoji-test.txt lists, including flags and skin tone variants. Skin tone
  /// modifiers and hair components on their own are not emoji.
  static String? qualify(String text) =>
      _qualified[_withoutEmojiSelectors(text)];

  /// The CLDR annotation of [emoji], a [qualify]-ed emoji. Skin tone variants
  /// share the annotation of their base emoji.
  static EmojiAnnotation? annotation(String emoji, {required bool chinese}) {
    final annotations = chinese ? _chinese : _english;
    return annotations[emoji] ?? annotations[_variantBases[emoji]];
  }

  /// The picker emoji whose English or Chinese name or keywords match
  /// [query], best matches first and otherwise in picker order. An emoji
  /// typed or pasted as the query matches itself.
  static List<CatalogEmoji> search(String query) {
    final normalized = normalizeSearchQuery(query);
    if (normalized.isEmpty) {
      return const [];
    }
    final typed = qualify(normalized);
    final typedBase = _variantBases[typed] ?? typed;
    final ranked = <(int, int, CatalogEmoji)>[];
    var order = 0;
    for (final emojis in _groups.values) {
      for (final entry in emojis) {
        final rank = entry.emoji == typedBase
            ? 0
            : _bestRank(normalized, [
                ?_english[entry.emoji],
                ?_chinese[entry.emoji],
              ]);
        if (rank != null) {
          ranked.add((rank, order, entry));
        }
        order++;
      }
    }
    ranked.sort((a, b) => a.$1 != b.$1 ? a.$1 - b.$1 : a.$2 - b.$2);
    return [for (final (_, _, entry) in ranked) entry];
  }

  /// How well [query], a [normalizeSearchQuery]-ed query, matches the
  /// [annotations] of an emoji or a user's own label for it, from 1 for an
  /// equal name, then an equal keyword, a name starting with it, a word of
  /// the name or of a keyword starting with it, to 5 for any text containing
  /// a non-Latin query. `null` when nothing matches.
  static int? rankMatch(String query, List<EmojiAnnotation> annotations) =>
      _bestRank(query, annotations);

  static int? _bestRank(String query, List<EmojiAnnotation> annotations) {
    int? best;
    void consider(int rank) {
      if (best == null || rank < best!) {
        best = rank;
      }
    }

    // Chinese has no spaces between words, but a Latin query matching inside
    // words would find "location" for "cat".
    final matchesInsideWords = query.runes.any((codePoint) => codePoint > 0x7F);
    for (final annotation in annotations) {
      final name = annotation.name.toLowerCase();
      if (name == query) {
        consider(1);
      } else if (name.startsWith(query)) {
        consider(3);
      }
      for (final text in [name, ...annotation.keywords]) {
        final lowered = text.toLowerCase();
        if (lowered == query) {
          consider(2);
        } else if (lowered.split(' ').any((word) => word.startsWith(query))) {
          consider(4);
        } else if (matchesInsideWords && lowered.contains(query)) {
          consider(5);
        }
      }
    }
    return best;
  }
}

/// [query] as [EmojiCatalog.search] compares it with names and keywords.
String normalizeSearchQuery(String query) => query.trim().toLowerCase();

/// Splits [text] into its grapheme clusters without whitespace, which a
/// skin tone modifier joins when it follows a space, and qualifies each one
/// with [EmojiCatalog.qualify]; clusters that are not emoji come back as
/// `null`.
List<(String, String?)> splitEmojiInput(String text) => [
  for (final cluster in text.characters.map((cluster) => cluster.trim()))
    if (cluster.isNotEmpty) (cluster, EmojiCatalog.qualify(cluster)),
];

String _withoutEmojiSelectors(String text) => text.replaceAll('\u{FE0F}', '');

Map<String, EmojiAnnotation> _parseAnnotations(String lines) {
  final annotations = <String, EmojiAnnotation>{};
  for (final line in lines.split('\n')) {
    if (line.isEmpty) {
      continue;
    }
    final [emoji, name, keywords] = line.split('\t');
    annotations[emoji] = EmojiAnnotation(
      name,
      keywords.isEmpty ? const [] : keywords.split('|'),
    );
  }
  return annotations;
}
