import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';

List<String> _emoji(CustomEmojiController controller) => [
  for (final item in controller.value) item.emoji,
];

void main() {
  group('CustomEmojiController', () {
    late int saves;
    late CustomEmojiController controller;

    setUp(() {
      saves = 0;
      controller = CustomEmojiController(onChanged: () => saves++);
    });

    tearDown(() => controller.dispose());

    test('adds in order and skips duplicates', () {
      expect(
        controller.add(const [
          CustomEmoji('🇨🇳'),
          CustomEmoji('🇯🇵'),
          CustomEmoji('🇨🇳'),
        ]),
        isTrue,
      );
      expect(
        controller.add(const [CustomEmoji('🇯🇵'), CustomEmoji('🇫🇷')]),
        isTrue,
      );
      expect(_emoji(controller), ['🇨🇳', '🇯🇵', '🇫🇷']);
      expect(saves, 2);

      expect(controller.add(const [CustomEmoji('🇫🇷')]), isTrue);
      expect(saves, 2);
    });

    test('adds nothing when the new emoji would not all fit', () {
      final flags = [
        for (var i = 0; i < CustomEmojiController.maxCount - 1; i++)
          CustomEmoji(_distinctEmoji(i)),
      ];
      expect(controller.add(flags), isTrue);
      expect(controller.remaining, 1);

      expect(
        controller.add(const [CustomEmoji('😀'), CustomEmoji('😃')]),
        isFalse,
      );
      expect(controller.value, hasLength(CustomEmojiController.maxCount - 1));

      expect(controller.add(const [CustomEmoji('😀')]), isTrue);
      expect(controller.isFull, isTrue);
      expect(controller.add(const [CustomEmoji('😃')]), isFalse);
      // An emoji already in the list costs nothing, even when full.
      expect(controller.add(const [CustomEmoji('😀')]), isTrue);
    });

    test('restore drops duplicates and entries beyond the limit', () {
      controller.restore([
        const CustomEmoji('😀'),
        const CustomEmoji('😀', label: 'dup'),
        for (var i = 0; i < CustomEmojiController.maxCount + 5; i++)
          CustomEmoji(_distinctEmoji(i)),
      ]);
      expect(controller.value, hasLength(CustomEmojiController.maxCount));
      expect(controller.value.first, const CustomEmoji('😀'));
      expect(saves, 0);
    });

    test('removes, puts back, renames and moves', () {
      controller.add(const [
        CustomEmoji('🇨🇳'),
        CustomEmoji('🇯🇵'),
        CustomEmoji('🇫🇷'),
      ]);

      final removed = controller.remove('🇯🇵');
      expect(removed, (1, const CustomEmoji('🇯🇵')));
      expect(_emoji(controller), ['🇨🇳', '🇫🇷']);
      controller.insert(removed!.$1, removed.$2);
      expect(_emoji(controller), ['🇨🇳', '🇯🇵', '🇫🇷']);

      controller.rename('🇫🇷', '  France ');
      expect(controller.value.last.label, 'France');
      controller.rename('🇫🇷', ' ');
      expect(controller.value.last.label, isNull);

      controller.move('🇫🇷', 0);
      expect(_emoji(controller), ['🇫🇷', '🇨🇳', '🇯🇵']);
      controller.move('🇫🇷', 2);
      expect(_emoji(controller), ['🇨🇳', '🇯🇵', '🇫🇷']);
    });

    test('round-trips through JSON and rejects what is not an emoji', () {
      controller.add(const [CustomEmoji('🇨🇳', label: 'home')]);
      expect(controller.toJson(), [
        {'emoji': '🇨🇳', 'label': 'home'},
      ]);
      expect(CustomEmoji.fromJson({'emoji': '❤'}), const CustomEmoji('❤️'));
      expect(CustomEmoji.fromJson({'emoji': 'hello'}), isNull);
      expect(CustomEmoji.fromJson('🇨🇳'), isNull);
    });
  });

  group('CustomEmoji search', () {
    test('matches its label and its CLDR names in both languages', () {
      const flag = CustomEmoji('🇨🇳', label: 'home');
      expect(flag.searchRank('home'), isNotNull);
      expect(flag.searchRank('china'), isNotNull);
      expect(flag.searchRank('中国'), isNotNull);
      expect(flag.searchRank('🇨🇳'), 0);
      expect(flag.searchRank('japan'), isNull);
    });
  });

  group('recognizeCustomEmojiInput', () {
    List<(String, CustomEmojiInputStatus)> recognize(
      String text, [
      Set<String> added = const {},
    ]) => recognizeCustomEmojiInput(text, added.contains);

    test('a single emoji', () {
      expect(recognize('😀'), [('😀', CustomEmojiInputStatus.addable)]);
      expect(recognize('❤'), [('❤️', CustomEmojiInputStatus.addable)]);
    });

    test('flags', () {
      expect(recognize('🇨🇳🇯🇵'), [
        ('🇨🇳', CustomEmojiInputStatus.addable),
        ('🇯🇵', CustomEmojiInputStatus.addable),
      ]);
    });

    test('several emoji mixed with text, each repeated emoji once', () {
      expect(recognize('hi 😀 there👍🏽😀'), [
        ('hi', CustomEmojiInputStatus.notEmoji),
        ('😀', CustomEmojiInputStatus.addable),
        ('there', CustomEmojiInputStatus.notEmoji),
        ('👍🏽', CustomEmojiInputStatus.addable),
      ]);
    });

    test('plain text and a lone skin tone modifier are not emoji', () {
      expect(recognize('abc'), [('abc', CustomEmojiInputStatus.notEmoji)]);
      expect(recognize('🏽'), [('🏽', CustomEmojiInputStatus.notEmoji)]);
      expect(recognize('hello 🏽'), [
        ('hello', CustomEmojiInputStatus.notEmoji),
        ('🏽', CustomEmojiInputStatus.notEmoji),
      ]);
    });

    test('emoji already in the list', () {
      expect(recognize('🇨🇳 😀', {'🇨🇳'}), [
        ('🇨🇳', CustomEmojiInputStatus.alreadyAdded),
        ('😀', CustomEmojiInputStatus.addable),
      ]);
    });
  });
}

/// A distinct single code point per [index], from U+1F400 on.
String _distinctEmoji(int index) => String.fromCharCode(0x1F400 + index);
