/// Completion of `:shortcode:` in the composer: where a shortcode is being
/// typed, and which standard emoji and image pack emoticons it suggests.
///
/// Standard emoji take their shortcodes from the English CLDR names of the
/// picker catalogue, so 👍 is `:thumbs_up:`; their English and Chinese names
/// and keywords are searched as well.
library;

import 'package:flutter/foundation.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/shortcodes.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

/// A suggestion list needs this many characters after the colon, so that
/// plain text such as `:)` or `a:b` stays quiet.
const minShortcodeQueryLength = 2;

/// How many suggestions the list offers at most.
const maxEmojiSuggestions = 8;

/// The `:query` before the cursor; [start] is the colon.
typedef ShortcodeQuery = ({int start, String query});

/// The shortcode being typed right before [cursor], if suggestions should
/// show for it. With [markdown], backtick code and links count as they will
/// when sent, and so does code whose closing backtick is not typed yet.
ShortcodeQuery? shortcodeQueryAt(
  FormattedText text,
  int cursor, {
  bool markdown = true,
}) {
  final source = text.text;
  if (cursor < 0 || cursor > source.length) {
    return null;
  }
  final colon = shortcodeColonBefore(source, cursor);
  if (colon == null) {
    return null;
  }
  final query = source.substring(colon + 1, cursor);
  if (query.runes.length < minShortcodeQueryLength ||
      !canOpenShortcode(source, colon) ||
      _isInCodeOrLink(text, colon, cursor, markdown: markdown)) {
    return null;
  }
  return (start: colon, query: query);
}

/// The `:shortcode:` whose closing colon sits right before [cursor], outside
/// code and links as in [shortcodeQueryAt].
ShortcodeToken? completedShortcodeBefore(
  FormattedText text,
  int cursor, {
  bool markdown = true,
}) {
  final token = shortcodeTokenEndingAt(text.text, cursor);
  if (token == null ||
      _isInCodeOrLink(text, token.start, token.end, markdown: markdown)) {
    return null;
  }
  return token;
}

bool _isInCodeOrLink(
  FormattedText text,
  int start,
  int end, {
  required bool markdown,
}) =>
    richCodeOrLinkCovers(text, start, end) ||
    (markdown &&
        markdownCodeOrLinkCoverage(text, [
          (start: start, end: end),
        ], unclosedAsCode: true).single);

/// A suggested emoji and the `:shortcode:` it answers to.
@immutable
sealed class EmojiSuggestion {
  const EmojiSuggestion();

  String get shortcode;
}

@immutable
final class StandardEmojiSuggestion extends EmojiSuggestion {
  const StandardEmojiSuggestion(this.entry, this.shortcode);

  final CatalogEmoji entry;

  @override
  final String shortcode;

  @override
  bool operator ==(Object other) =>
      other is StandardEmojiSuggestion && other.entry.emoji == entry.emoji;

  @override
  int get hashCode => entry.emoji.hashCode;
}

@immutable
final class CustomEmojiSuggestion extends EmojiSuggestion {
  const CustomEmojiSuggestion(this.image, {required this.packName});

  final ImagePackImage image;
  final String packName;

  @override
  String get shortcode => image.shortcode;

  @override
  bool operator ==(Object other) =>
      other is CustomEmojiSuggestion &&
      other.image.shortcode == image.shortcode &&
      other.image.url == image.url;

  @override
  int get hashCode => Object.hash(image.shortcode, image.url);
}

/// The shortcode of a picker emoji: its English CLDR name in lower case
/// with underscores between the words.
String standardShortcodeOf(String name) => name
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{N}+]+', unicode: true), '_')
    .replaceAll(RegExp(r'^_+|_+$'), '');

/// The searchable terms of a picker emoji, lower-cased once.
class _IndexedEmoji {
  _IndexedEmoji({
    required this.entry,
    required this.shortcode,
    required this.keywords,
    required this.words,
    required this.chineseName,
    required this.chineseKeywords,
  });

  final CatalogEmoji entry;
  final String shortcode;

  /// English keywords, both as written and as shortcodes.
  final Set<String> keywords;

  /// The words of the English name and keywords.
  final Set<String> words;

  final String chineseName;
  final List<String> chineseKeywords;
}

/// The picker catalogue prepared for shortcode lookups.
///
/// Building it parses the whole English and Chinese catalogue, about 30 ms
/// in a release build, so the composer has it built on another isolate
/// ahead of the first query with [prepare]; a query that comes first builds
/// it on the spot.
abstract final class EmojiShortcodeIndex {
  static _ShortcodeIndex? _index;
  static Future<void>? _preparing;

  static _ShortcodeIndex get _built => _index ??= _buildShortcodeIndex(null);

  static List<_IndexedEmoji> get _entries => _built.entries;

  /// Builds the index on another isolate unless it is built or being built.
  static Future<void> prepare() => _preparing ??= _prepare();

  static Future<void> _prepare() async {
    if (_index != null) {
      return;
    }
    final index = await compute(_buildShortcodeIndex, null);
    _index ??= index;
  }

  /// The picker emoji whose shortcode is exactly [shortcode].
  static CatalogEmoji? standardEmoji(String shortcode) =>
      _built.byShortcode[shortcode.toLowerCase()];
}

class _ShortcodeIndex {
  _ShortcodeIndex(this.entries)
    : byShortcode = {
        for (final indexed in entries) indexed.shortcode: indexed.entry,
      };

  final List<_IndexedEmoji> entries;
  final Map<String, CatalogEmoji> byShortcode;
}

_ShortcodeIndex _buildShortcodeIndex(void _) =>
    _ShortcodeIndex([for (final entry in EmojiCatalog.all) ?_indexed(entry)]);

_IndexedEmoji? _indexed(CatalogEmoji entry) {
  final english = EmojiCatalog.annotation(entry.emoji, chinese: false);
  if (english == null) {
    return null;
  }
  final chinese = EmojiCatalog.annotation(entry.emoji, chinese: true);
  final shortcode = standardShortcodeOf(english.name);
  final keywords = {
    for (final keyword in english.keywords) ...[
      keyword.toLowerCase(),
      standardShortcodeOf(keyword),
    ],
  };
  return _IndexedEmoji(
    entry: entry,
    shortcode: shortcode,
    keywords: keywords,
    words: {
      ...shortcode.split('_'),
      for (final keyword in keywords) ...keyword.split(RegExp('[ _]')),
    }..remove(''),
    chineseName: chinese?.name ?? '',
    chineseKeywords: chinese?.keywords ?? const [],
  );
}

/// How well [query] matches, from 0 for the exact shortcode, then a
/// shortcode starting with it, an equal keyword, to 3 for a word starting
/// with it; `null` when nothing matches.
int? _rankStandard(_IndexedEmoji emoji, String query, {required bool latin}) {
  if (!latin) {
    if (emoji.chineseName == query) return 0;
    if (emoji.chineseName.startsWith(query)) return 1;
    if (emoji.chineseKeywords.contains(query)) return 2;
    if (emoji.chineseName.contains(query) ||
        emoji.chineseKeywords.any((keyword) => keyword.contains(query))) {
      return 3;
    }
  }
  if (emoji.shortcode == query) return 0;
  if (emoji.shortcode.startsWith(query)) return 1;
  if (emoji.keywords.contains(query)) return 2;
  if (emoji.words.any((word) => word.startsWith(query)) ||
      emoji.keywords.any((keyword) => keyword.startsWith(query))) {
    return 3;
  }
  return null;
}

int? _rankCustom(ImagePackImage image, String query) {
  final shortcode = image.shortcode.toLowerCase();
  if (shortcode == query) return 0;
  if (shortcode.startsWith(query)) return 1;
  if (shortcode.contains(query)) return 3;
  return null;
}

/// The suggestions for [query], typed after a colon: best matches first,
/// and among equal matches the [recent] emoji in their order, then the
/// emoticons of [packs], then the catalogue in picker order.
List<EmojiSuggestion> emojiSuggestions(
  String query, {
  List<String> recent = const [],
  List<ImagePack> packs = const [],
  int limit = maxEmojiSuggestions,
}) {
  final normalized = query.toLowerCase();
  if (normalized.runes.length < minShortcodeQueryLength) {
    return const [];
  }
  final latin = !normalized.runes.any((codePoint) => codePoint > 0x7F);
  final recency = <String, int>{};
  for (final (index, emoji) in recent.indexed) {
    final qualified = EmojiCatalog.qualify(emoji);
    if (qualified != null) {
      recency.putIfAbsent(EmojiCatalog.baseOf(qualified), () => index);
    }
  }

  final ranked = <(int, int, int, EmojiSuggestion)>[];
  final seenShortcodes = <String>{};
  var order = 0;
  for (final pack in packs) {
    for (final image in pack.emoticons) {
      if (!seenShortcodes.add(image.shortcode)) {
        continue;
      }
      if (_rankCustom(image, normalized) case final rank?) {
        ranked.add((
          rank,
          1,
          order,
          CustomEmojiSuggestion(image, packName: pack.displayName),
        ));
      }
      order++;
    }
  }
  for (final (index, emoji) in EmojiShortcodeIndex._entries.indexed) {
    if (_rankStandard(emoji, normalized, latin: latin) case final rank?) {
      final recentIndex = recency[emoji.entry.emoji];
      ranked.add((
        rank,
        recentIndex == null ? 2 : 0,
        recentIndex ?? index,
        StandardEmojiSuggestion(emoji.entry, emoji.shortcode),
      ));
    }
  }
  ranked.sort((a, b) {
    if (a.$1 != b.$1) return a.$1 - b.$1;
    if (a.$2 != b.$2) return a.$2 - b.$2;
    return a.$3 - b.$3;
  });
  return [for (final (_, _, _, suggestion) in ranked.take(limit)) suggestion];
}

/// The emoticon of [packs] answering to exactly [shortcode].
ImagePackImage? customEmoticon(List<ImagePack> packs, String shortcode) {
  for (final pack in packs) {
    for (final image in pack.emoticons) {
      if (image.shortcode == shortcode) {
        return image;
      }
    }
  }
  return null;
}
