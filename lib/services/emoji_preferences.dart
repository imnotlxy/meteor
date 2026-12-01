import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

/// The account's recently used emoji, which also make up the quick
/// reactions of the message menu. Rust keeps them in account data, so they
/// follow the account across devices and Element clients, and pushes every
/// change here.
class EmojiPreferences {
  EmojiPreferences._();

  @visibleForTesting
  EmojiPreferences.forTesting();

  static final EmojiPreferences instance = EmojiPreferences._();

  /// How many quick reactions the message menu shows.
  static const quickReactionCount = 6;

  /// Fill the quick reactions up while there are too few recent emoji.
  static const defaultQuickReactions = ['👍', '❤️', '😂', '😮', '😢', '🙏'];

  /// Element shows as many in its picker.
  static const recentEmojiShown = 24;

  /// Most used first, as many as the account keeps.
  final recentEmoji = ValueNotifier<List<String>>(const []);

  /// What the message menu shows right now.
  List<String> quickReactions({EmojiSkinTone skinTone = EmojiSkinTone.none}) =>
      resolveQuickReactions(recent: recentEmoji.value, skinTone: skinTone);

  StreamSubscription<List<String>>? _recentChanges;

  void start() {
    _recentChanges ??= HubEvents.recentEmoji.listen(
      (emoji) => recentEmoji.value = emoji,
    );
  }

  void stop() {
    unawaited(_recentChanges?.cancel());
    _recentChanges = null;
  }

  /// Loads what sync last stored once a session is running; later changes
  /// arrive as events.
  Future<void> reload() async {
    final session = AccountSession.current;
    try {
      final recent = await Hub.recentEmoji();
      if (session.isCurrent) {
        recentEmoji.value = recent;
      }
    } on HubException {
      // A convenience; the picker shows no recent emoji until the next change.
    }
  }

  void clear() {
    recentEmoji.value = const [];
  }

  /// Counts a reaction the user added.
  void recordReaction(String key) {
    final emoji = EmojiCatalog.qualify(key);
    if (emoji != null) {
      _record([emoji]);
    }
  }

  /// Counts each emoji of a message the user sent once.
  void recordMessage(String text) => _record(emojiUsedIn(text));

  void _record(Iterable<String> emoji) {
    if (emoji.isEmpty) {
      return;
    }
    Hub.recordRecentEmoji(emoji.toList()).catchError((Object _) {}).ignore();
  }
}

/// The emoji of [text], each once and in its fully qualified form, so
/// `👩‍⚕` typed without its selector counts as `👩‍⚕️`.
Set<String> emojiUsedIn(String text) => {
  for (final (cluster, qualified) in splitEmojiInput(text))
    if (qualified != null && _isShownAsEmoji(cluster, qualified)) qualified,
};

const _textSelector = 0xFE0E;
const _emojiSelector = 0xFE0F;

/// Whether [cluster] as typed is shown as emoji. A single character such as
/// © is emoji only when its fully qualified form is itself or it carries the
/// emoji selector, so plain text is not mistaken for emoji; sequences (ZWJ,
/// keycaps, skin tones, flags) are emoji even without their selectors.
bool _isShownAsEmoji(String cluster, String qualified) {
  final runes = cluster.runes.toList();
  if (runes.contains(_textSelector)) {
    return false;
  }
  return cluster == qualified ||
      runes.contains(_emojiSelector) ||
      runes.length > 1;
}

/// The quick reactions to show: the most used emoji, ties most recent
/// first, in [skinTone] where they have one and each once, filled up with
/// the defaults. Only the counts order them, so a use moves an emoji only
/// once its count reaches another's.
List<String> resolveQuickReactions({
  required List<String> recent,
  EmojiSkinTone skinTone = EmojiSkinTone.none,
}) {
  final reactions = <String>{};
  for (final candidate in [
    ...recent,
    ...EmojiPreferences.defaultQuickReactions,
  ]) {
    final emoji = EmojiCatalog.qualify(candidate) ?? candidate;
    reactions.add(EmojiCatalog.entry(emoji)?.withSkinTone(skinTone) ?? emoji);
    if (reactions.length == EmojiPreferences.quickReactionCount) {
      break;
    }
  }
  return List.unmodifiable(reactions);
}
