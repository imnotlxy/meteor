import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

void main() {
  group('resolveQuickReactions', () {
    test('without recent emoji shows the defaults', () {
      expect(
        resolveQuickReactions(recent: const []),
        EmojiPreferences.defaultQuickReactions,
      );
    });

    test('tops the most used emoji up with the defaults, each once', () {
      expect(resolveQuickReactions(recent: const ['🎉', '😂']), [
        '🎉',
        '😂',
        '👍',
        '❤️',
        '😮',
        '😢',
      ]);
    });

    test('shows only as many as the menu holds, in count order', () {
      expect(
        resolveQuickReactions(
          recent: const ['🔥', '👀', '✅', '🎉', '😂', '🙂', '🚀'],
        ),
        ['🔥', '👀', '✅', '🎉', '😂', '🙂'],
      );
    });

    test('qualifies text forms and applies the skin tone once', () {
      expect(
        resolveQuickReactions(
          recent: const ['❤', '👍🏽'],
          skinTone: EmojiSkinTone.medium,
        ),
        ['❤️', '👍🏽', '😂', '😮', '😢', '🙏🏽'],
      );
    });

    test('still fills the menu when the skin tone merges two emoji', () {
      expect(
        resolveQuickReactions(
          recent: const ['👍', '👍🏽', '❤️', '😂', '😮', '😢'],
          skinTone: EmojiSkinTone.medium,
        ),
        ['👍🏽', '❤️', '😂', '😮', '😢', '🙏🏽'],
      );
    });
  });

  group('emojiUsedIn', () {
    test('counts each emoji of a message once', () {
      expect(emojiUsedIn('hi 😀 there 😀👍🏿 🇫🇷'), {'😀', '👍🏿', '🇫🇷'});
    });

    test('text that is emoji only with a selector needs the selector', () {
      expect(emojiUsedIn('© 2026 ™'), isEmpty);
      expect(emojiUsedIn('❤️'), {'❤️'});
      expect(emojiUsedIn('❤\u{FE0E}'), isEmpty);
    });

    test('sequences without their selectors count in qualified form', () {
      expect(emojiUsedIn('👩\u200D⚕ and 👩\u200D⚕\u{FE0F}'), {
        '👩\u200D⚕\u{FE0F}',
      });
      expect(emojiUsedIn('1\u20E3'), {'1\u{FE0F}\u20E3'});
    });
  });
}
