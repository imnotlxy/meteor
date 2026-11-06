import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

Finder _tooltip(String message) => find.byWidgetPredicate(
  (widget) => widget is Tooltip && widget.message == message,
);

/// The emoji of "My emoji" tiles in the order they are laid out.
List<String> _tileOrder(WidgetTester tester, List<String> emoji) {
  final positions = {
    for (final e in emoji) e: tester.getTopLeft(find.text(e).first),
  };
  return [...emoji]..sort((a, b) {
    final pa = positions[a]!;
    final pb = positions[b]!;
    return pa.dy != pb.dy ? pa.dy.compareTo(pb.dy) : pa.dx.compareTo(pb.dx);
  });
}

void main() {
  late CustomEmojiController customEmoji;
  late List<String> selected;

  setUp(() {
    customEmoji = CustomEmojiController();
    selected = [];
  });

  tearDown(() => customEmoji.dispose());

  Widget buildPicker({
    TargetPlatform platform = TargetPlatform.android,
    EmojiSkinTone skinTone = EmojiSkinTone.none,
  }) {
    return MaterialApp(
      theme: ThemeData(platform: platform),
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 380,
            height: 460,
            child: EmojiPicker(
              customEmoji: customEmoji,
              skinTone: skinTone,
              onSelected: selected.add,
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('opens on the first group while my emoji are empty', (
    tester,
  ) async {
    await tester.pumpWidget(buildPicker());

    expect(find.byType(Tab), findsNWidgets(9));
    expect(find.text('😀'), findsOneWidget);
    await tester.tap(find.text('😀'));
    expect(selected, ['😀']);
  });

  testWidgets('each group tab shows its emoji', (tester) async {
    await tester.pumpWidget(buildPicker());

    await tester.tap(_tooltip('Animals & nature'));
    await tester.pumpAndSettle();
    expect(find.text('🐵'), findsOneWidget);
    expect(find.text('😀'), findsNothing);

    await tester.ensureVisible(_tooltip('Symbols'));
    await tester.pumpAndSettle();
    await tester.tap(_tooltip('Symbols'));
    await tester.pumpAndSettle();
    expect(find.text('🏧'), findsOneWidget);
  });

  testWidgets('every tab keeps a full touch target on a narrow picker', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(buildPicker());

    expect(
      tester.getSize(_tooltip('Animals & nature')).width,
      greaterThanOrEqualTo(kMinInteractiveDimension),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('my emoji start as an add tile with a hint', (tester) async {
    await tester.pumpWidget(buildPicker());
    await tester.tap(_tooltip('My emoji'));
    await tester.pumpAndSettle();

    expect(
      find.text("Add emoji that aren't in the picker, such as flags"),
      findsOneWidget,
    );
    expect(find.text('Edit'), findsNothing);
    expect(_tooltip('Add emoji'), findsOneWidget);
  });

  testWidgets('adds emoji from the dialog, explaining what is not emoji', (
    tester,
  ) async {
    customEmoji.add(const [CustomEmoji('🇫🇷')]);
    await tester.pumpWidget(buildPicker());

    await tester.tap(_tooltip('Add emoji'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '🇨🇳 abc 🏽 🇫🇷');
    await tester.pump();

    expect(find.text('Not an emoji'), findsNWidgets(2));
    expect(find.text('Added'), findsOneWidget);
    // A single new emoji may get a name.
    expect(find.text('Name or keywords (optional)'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'home');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(customEmoji.value, const [
      CustomEmoji('🇫🇷'),
      CustomEmoji('🇨🇳', label: 'home'),
    ]);
    expect(find.text('🇨🇳'), findsOneWidget);
  });

  testWidgets('the add button stays off without emoji or room for them', (
    tester,
  ) async {
    customEmoji.add([
      for (var i = 0; i < CustomEmojiController.maxCount - 1; i++)
        CustomEmoji(String.fromCharCode(0x1F400 + i)),
    ]);
    await tester.pumpWidget(buildPicker());
    await tester.scrollUntilVisible(
      _tooltip('Add emoji'),
      400,
      scrollable: find.descendant(
        of: find.byType(CustomEmojiSection),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.tap(_tooltip('Add emoji'));
    await tester.pumpAndSettle();

    FilledButton addButton() =>
        tester.widget(find.widgetWithText(FilledButton, 'Add'));
    expect(addButton().onPressed, isNull);

    await tester.enterText(find.byType(TextField).last, 'abc');
    await tester.pump();
    expect(addButton().onPressed, isNull);

    await tester.enterText(find.byType(TextField).last, '🇨🇳🇯🇵');
    await tester.pump();
    expect(addButton().onPressed, isNull);
    expect(find.text('Only 1 more can be added (up to 200)'), findsOneWidget);
    // Several emoji at once get no name field.
    expect(find.text('Name or keywords (optional)'), findsNothing);

    await tester.enterText(find.byType(TextField).last, '🇨🇳');
    await tester.pump();
    expect(addButton().onPressed, isNotNull);
  });

  group('pasting many emoji', () {
    final sixty = [
      for (final entry in EmojiCatalog.group(EmojiGroup.smileysAndEmotion))
        entry.emoji,
    ].take(60).toList();

    Future<void> paste(WidgetTester tester) async {
      tester.view.physicalSize = const Size(400, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(buildPicker());
      await tester.tap(_tooltip('My emoji'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        _tooltip('Add emoji'),
        400,
        scrollable: find.descendant(
          of: find.byType(CustomEmojiSection),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.ensureVisible(_tooltip('Add emoji'));
      await tester.pumpAndSettle();
      await tester.tap(_tooltip('Add emoji'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, sixty.join());
      await tester.pump();
    }

    bool isOnScreen(WidgetTester tester, Finder finder) {
      final rect = tester.getRect(finder);
      return (Offset.zero & const Size(400, 640)).contains(rect.topLeft) &&
          (Offset.zero & const Size(400, 640)).contains(rect.bottomRight);
    }

    testWidgets('scrolls the preview and keeps the add button usable', (
      tester,
    ) async {
      await paste(tester);

      expect(tester.takeException(), isNull);
      final input = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      expect(isOnScreen(tester, input), isTrue);
      final addButton = find.widgetWithText(FilledButton, 'Add');
      expect(isOnScreen(tester, addButton), isTrue);
      await tester.tap(addButton);
      await tester.pumpAndSettle();

      expect([for (final item in customEmoji.value) item.emoji], sixty);
    });

    testWidgets('keeps the note that they do not fit in view', (tester) async {
      customEmoji.add([
        for (var i = 0; i < CustomEmojiController.maxCount - 10; i++)
          CustomEmoji(String.fromCharCode(0x1F400 + i)),
      ]);
      await paste(tester);

      expect(tester.takeException(), isNull);
      final note = find.text('Only 10 more can be added (up to 200)');
      expect(note, findsOneWidget);
      expect(isOnScreen(tester, note), isTrue);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Add'))
            .onPressed,
        isNull,
      );
    });
  });

  testWidgets('removes from the menu and undoes in place', (tester) async {
    customEmoji.add(const [
      CustomEmoji('🇨🇳'),
      CustomEmoji('🇯🇵'),
      CustomEmoji('🇫🇷'),
    ]);
    await tester.pumpWidget(buildPicker());

    await tester.longPress(find.text('🇯🇵'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();

    expect(find.text('🇯🇵'), findsNothing);
    expect(find.text('Removed 🇯🇵'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('Removed 🇯🇵'), findsNothing);
    expect(
      [for (final item in customEmoji.value) item.emoji],
      ['🇨🇳', '🇯🇵', '🇫🇷'],
    );
  });

  testWidgets('renames and moves to the front from a right click', (
    tester,
  ) async {
    customEmoji.add(const [CustomEmoji('🇨🇳'), CustomEmoji('🇯🇵')]);
    await tester.pumpWidget(buildPicker(platform: TargetPlatform.linux));

    await tester.tap(find.text('🇯🇵'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move to front'));
    await tester.pumpAndSettle();
    expect(customEmoji.value.first.emoji, '🇯🇵');

    await tester.tap(find.text('🇨🇳'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'home');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(customEmoji.value.last, const CustomEmoji('🇨🇳', label: 'home'));
  });

  testWidgets('edit mode removes with badges and reorders by dragging', (
    tester,
  ) async {
    const emoji = ['🇨🇳', '🇯🇵', '🇫🇷'];
    customEmoji.add([for (final e in emoji) CustomEmoji(e)]);
    await tester.pumpWidget(buildPicker(platform: TargetPlatform.linux));

    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.text('Done'), findsOneWidget);
    expect(_tooltip('Add emoji'), findsNothing);
    expect(_tooltip('Remove'), findsNWidgets(3));

    final gesture = await tester.startGesture(
      tester.getCenter(find.text('🇨🇳')),
    );
    await tester.pump(kLongPressTimeout ~/ 10);
    await gesture.moveTo(tester.getCenter(find.text('🇯🇵').first));
    await tester.pump();
    await gesture.moveTo(tester.getCenter(find.text('🇫🇷').first));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(
      [for (final item in customEmoji.value) item.emoji],
      ['🇯🇵', '🇫🇷', '🇨🇳'],
    );
    expect(_tileOrder(tester, emoji), ['🇯🇵', '🇫🇷', '🇨🇳']);

    await tester.tap(_tooltip('Remove').first);
    await tester.pumpAndSettle();
    expect(customEmoji.value, hasLength(2));
    expect(find.text('Removed 🇯🇵'), findsOneWidget);

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(_tooltip('Add emoji'), findsOneWidget);
  });

  testWidgets('touch screens reorder after a long press', (tester) async {
    const emoji = ['🇨🇳', '🇯🇵'];
    customEmoji.add([for (final e in emoji) CustomEmoji(e)]);
    await tester.pumpWidget(buildPicker());
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();

    final gesture = await tester.startGesture(
      tester.getCenter(find.text('🇨🇳')),
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await gesture.moveTo(tester.getCenter(find.text('🇯🇵').first));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    expect(
      [for (final item in customEmoji.value) item.emoji],
      ['🇯🇵', '🇨🇳'],
    );
  });

  testWidgets('dragging to the bottom edge scrolls my emoji', (tester) async {
    customEmoji.add([
      for (var i = 0; i < CustomEmojiController.maxCount; i++)
        CustomEmoji(String.fromCharCode(0x1F400 + i)),
    ]);
    await tester.pumpWidget(buildPicker(platform: TargetPlatform.linux));
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    final scrollable = find.descendant(
      of: find.byType(CustomEmojiSection),
      matching: find.byType(Scrollable),
    );
    ScrollPosition position() =>
        tester.state<ScrollableState>(scrollable).position;
    expect(position().pixels, 0);

    final first = String.fromCharCode(0x1F400);
    final gesture = await tester.startGesture(
      tester.getCenter(find.text(first)),
    );
    await gesture.moveBy(const Offset(0, 20));
    await tester.pump();
    await gesture.moveTo(
      tester.getBottomLeft(scrollable) + const Offset(40, -8),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final scrolledDown = position().pixels;
    expect(scrolledDown, greaterThan(0));

    await gesture.moveTo(tester.getTopLeft(scrollable) + const Offset(40, 8));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(position().pixels, lessThan(scrolledDown));

    await gesture.up();
    await tester.pumpAndSettle();
    expect(customEmoji.value, hasLength(CustomEmojiController.maxCount));
    expect(find.text('Done'), findsOneWidget);
  });

  testWidgets('shows skin tones on a long press', (tester) async {
    await tester.pumpWidget(buildPicker());
    await tester.tap(_tooltip('People & body'));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('👋'));
    await tester.pumpAndSettle();
    expect(find.text('👋🏽'), findsOneWidget);
    await tester.tap(find.text('👋🏽'));
    await tester.pumpAndSettle();

    expect(selected, ['👋🏽']);
    expect(find.text('👋🏽'), findsNothing);
  });

  group('default skin tone', () {
    testWidgets('shows and picks emoji in it', (tester) async {
      await tester.pumpWidget(buildPicker(skinTone: EmojiSkinTone.dark));
      await tester.tap(_tooltip('People & body'));
      await tester.pumpAndSettle();

      expect(find.text('👋'), findsNothing);
      await tester.tap(find.text('👋🏿'));
      expect(selected, ['👋🏿']);
    });

    testWidgets('a long press still offers every tone', (tester) async {
      await tester.pumpWidget(buildPicker(skinTone: EmojiSkinTone.dark));
      await tester.tap(_tooltip('People & body'));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('👋🏿'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('👋'));
      await tester.pumpAndSettle();
      expect(selected, ['👋']);
      expect(find.text('👋🏿'), findsOneWidget);
    });

    testWidgets('applies to my emoji, which offer every tone too', (
      tester,
    ) async {
      customEmoji.add(const [CustomEmoji('👍'), CustomEmoji('🇨🇳')]);
      await tester.pumpWidget(buildPicker(skinTone: EmojiSkinTone.medium));

      await tester.tap(find.text('👍🏽'));
      expect(selected, ['👍🏽']);

      await tester.longPress(find.text('🇨🇳'));
      await tester.pumpAndSettle();
      expect(find.text('Skin tones'), findsNothing);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();

      await tester.longPress(find.text('👍🏽'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Skin tones'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('👍🏻'));
      await tester.pumpAndSettle();
      expect(selected, ['👍🏽', '👍🏻']);
      expect(customEmoji.value.first, const CustomEmoji('👍'));
    });
  });

  group('search', () {
    testWidgets('finds emoji by English and Chinese names', (tester) async {
      await tester.pumpWidget(buildPicker());

      await tester.enterText(find.byType(TextField), 'rainbow');
      await tester.pump();
      expect(find.byType(Tab), findsNothing);
      expect(find.text('🌈'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '彩虹');
      await tester.pump();
      expect(find.text('🌈'), findsOneWidget);
    });

    testWidgets('finds my emoji by label first', (tester) async {
      customEmoji.add(const [CustomEmoji('🇨🇳', label: 'home')]);
      await tester.pumpWidget(buildPicker());

      await tester.enterText(find.byType(TextField), 'home');
      await tester.pump();
      expect(find.text('🇨🇳'), findsOneWidget);
      expect(find.text('🏠'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('🇨🇳')).dx,
        lessThan(tester.getTopLeft(find.text('🏠')).dx),
      );
    });

    for (final query in ['thumbs', '赞']) {
      testWidgets('my emoji keep their skin tones ($query)', (tester) async {
        customEmoji.add(const [CustomEmoji('👍')]);
        await tester.pumpWidget(buildPicker());

        await tester.enterText(find.byType(TextField), query);
        await tester.pump();
        expect(find.text('👍'), findsOneWidget);
        await tester.longPress(find.text('👍'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('👍🏾'));
        await tester.pumpAndSettle();

        expect(selected, ['👍🏾']);
      });
    }

    testWidgets('offers to add an emoji query that matches nothing', (
      tester,
    ) async {
      await tester.pumpWidget(buildPicker());

      await tester.enterText(find.byType(TextField), 'zzzz');
      await tester.pump();
      expect(find.text('No emoji found'), findsOneWidget);
      expect(find.text('Add to my emoji'), findsNothing);

      await tester.enterText(find.byType(TextField), '🇨🇳');
      await tester.pump();
      await tester.tap(find.text('Add to my emoji'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Add'));
      await tester.pumpAndSettle();

      expect(customEmoji.value, const [CustomEmoji('🇨🇳')]);
      expect(find.text('No emoji found'), findsNothing);
      expect(find.text('🇨🇳'), findsNWidgets(2));
    });
  });
}
