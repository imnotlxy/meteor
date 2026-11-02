import 'package:flutter/foundation.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

/// An emoji the user keeps in "My emoji", such as a flag the picker leaves
/// out, with an optional name to search it by.
@immutable
class CustomEmoji {
  const CustomEmoji(this.emoji, {this.label});

  final String emoji;
  final String? label;

  /// `null` for entries that are not a single emoji, so a hand-edited
  /// settings file cannot put text into the picker.
  static CustomEmoji? fromJson(Object? json) {
    if (json is! Map<String, Object?>) {
      return null;
    }
    final emoji = switch (json['emoji']) {
      final String text => EmojiCatalog.qualify(text),
      _ => null,
    };
    if (emoji == null) {
      return null;
    }
    final label = json['label'];
    return CustomEmoji(
      emoji,
      label: normalizeLabel(label is String ? label : null),
    );
  }

  Map<String, Object?> toJson() => {'emoji': emoji, 'label': ?label};

  /// Blank labels mean "no label", so the CLDR name is searched instead.
  static String? normalizeLabel(String? label) {
    final trimmed = label?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  /// The user's label, else the CLDR name in the UI language.
  String? displayName({required bool chinese}) =>
      label ?? EmojiCatalog.annotation(emoji, chinese: chinese)?.name;

  /// How well [query] matches the label or either CLDR annotation, as
  /// [EmojiCatalog.rankMatch] ranks it.
  int? searchRank(String query) {
    final normalized = normalizeSearchQuery(query);
    if (normalized.isEmpty) {
      return null;
    }
    if (EmojiCatalog.qualify(normalized) == emoji) {
      return 0;
    }
    return EmojiCatalog.rankMatch(normalized, [
      if (label case final label?) EmojiAnnotation(label, const []),
      ?EmojiCatalog.annotation(emoji, chinese: false),
      ?EmojiCatalog.annotation(emoji, chinese: true),
    ]);
  }

  @override
  bool operator ==(Object other) =>
      other is CustomEmoji && other.emoji == emoji && other.label == label;

  @override
  int get hashCode => Object.hash(emoji, label);
}

/// The ordered "My emoji" list, unique by emoji and at most [maxCount] long.
/// Every change is handed to [onChanged] to be persisted.
class CustomEmojiController extends ChangeNotifier
    implements ValueListenable<List<CustomEmoji>> {
  CustomEmojiController({this.onChanged});

  static const maxCount = 200;

  final VoidCallback? onChanged;
  List<CustomEmoji> _items = const [];

  @override
  List<CustomEmoji> get value => _items;

  int get remaining => maxCount - _items.length;

  bool get isFull => remaining <= 0;

  bool contains(String emoji) => _items.any((item) => item.emoji == emoji);

  int indexOf(String emoji) => _items.indexWhere((item) => item.emoji == emoji);

  /// Replaces the list with what was loaded, dropping duplicates and
  /// anything beyond [maxCount] without persisting.
  void restore(Iterable<CustomEmoji> items) {
    _items = List.unmodifiable(_deduplicated(items).take(maxCount));
    notifyListeners();
  }

  /// Appends the [items] not in the list yet. Adds nothing and returns
  /// `false` when they would not all fit.
  bool add(Iterable<CustomEmoji> items) {
    final added = _deduplicated(items)
        .where((item) => !contains(item.emoji))
        .toList();
    if (added.length > remaining) {
      return false;
    }
    if (added.isNotEmpty) {
      _update([..._items, ...added]);
    }
    return true;
  }

  /// Removes [emoji] and returns where it was, so it can be put back with
  /// [insert].
  (int, CustomEmoji)? remove(String emoji) {
    final index = indexOf(emoji);
    if (index < 0) {
      return null;
    }
    final removed = _items[index];
    _update([..._items]..removeAt(index));
    return (index, removed);
  }

  /// Puts back an item taken out by [remove], at its old [index] if the list
  /// is still that long.
  void insert(int index, CustomEmoji item) {
    if (contains(item.emoji) || isFull) {
      return;
    }
    _update([..._items]..insert(index.clamp(0, _items.length), item));
  }

  void rename(String emoji, String? label) {
    final index = indexOf(emoji);
    if (index < 0) {
      return;
    }
    final renamed = CustomEmoji(
      emoji,
      label: CustomEmoji.normalizeLabel(label),
    );
    if (renamed == _items[index]) {
      return;
    }
    _update([..._items]..[index] = renamed);
  }

  /// Moves [emoji] to [index] of the list without it.
  void move(String emoji, int index) {
    final from = indexOf(emoji);
    if (from < 0) {
      return;
    }
    final items = [..._items];
    final item = items.removeAt(from);
    final to = index.clamp(0, items.length);
    if (to == from) {
      return;
    }
    _update(items..insert(to, item));
  }

  List<Object?> toJson() => [for (final item in _items) item.toJson()];

  void _update(List<CustomEmoji> items) {
    _items = List.unmodifiable(items);
    notifyListeners();
    onChanged?.call();
  }

  static Iterable<CustomEmoji> _deduplicated(Iterable<CustomEmoji> items) {
    final seen = <String>{};
    return items.where((item) => seen.add(item.emoji));
  }
}
