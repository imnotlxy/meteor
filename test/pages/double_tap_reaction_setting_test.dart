import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/pages/double_tap_reaction_setting.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

import '../support/test_settings.dart';

void main() {
  late AppSettingsController settings;
  late List<Future<void> Function()> pendingSaves;

  Future<void> pumpSetting(
    WidgetTester tester, {
    Future<void> Function(AppSettingsController settings)? configure,
    Widget? page,
  }) async {
    settings = createTestSettings();
    addTearDown(settings.dispose);
    if (configure != null) {
      await tester.runAsync(() => configure(settings));
    }
    pendingSaves = [];
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home:
              page ??
              Scaffold(
                body: DoubleTapReactionSetting(onSave: pendingSaves.add),
              ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  /// Runs what the setting asked to save off the fake clock, on which real
  /// file writes never finish.
  Future<void> save(WidgetTester tester) async {
    await tester.runAsync(() async {
      for (final save in pendingSaves) {
        await save();
      }
    });
    pendingSaves.clear();
    await tester.pumpAndSettle();
  }

  Finder emojiTile() => find.widgetWithText(ListTile, 'Double-tap reaction');

  String shownEmoji(WidgetTester tester) => tester
      .widget<EmojiGlyph>(
        find.descendant(of: emojiTile(), matching: find.byType(EmojiGlyph)),
      )
      .emoji;

  testWidgets('it is on and reacts with a thumbs up until changed', (
    tester,
  ) async {
    await pumpSetting(tester);

    expect(
      tester
          .widget<SwitchListTile>(
            find.widgetWithText(SwitchListTile, 'Double-tap to react'),
          )
          .value,
      isTrue,
    );
    expect(shownEmoji(tester), '👍');
  });

  testWidgets('the thumbs up is shown in the skin tone of the settings', (
    tester,
  ) async {
    await pumpSetting(
      tester,
      configure: (settings) => settings.setEmojiSkinTone(EmojiSkinTone.dark),
    );

    expect(shownEmoji(tester), '👍🏿');
  });

  testWidgets('turning it off hides the choice of the emoji', (tester) async {
    await pumpSetting(tester);

    await tester.tap(find.byType(SwitchListTile));
    await save(tester);

    expect(settings.doubleTapReactionEnabled, isFalse);
    expect(emojiTile(), findsNothing);
  });

  testWidgets('the emoji picked in the picker becomes the reaction', (
    tester,
  ) async {
    await pumpSetting(tester);

    await tester.tap(emojiTile());
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(EmojiPicker), matching: find.text('😀')),
    );
    await tester.pumpAndSettle();
    await save(tester);

    expect(find.byType(EmojiPicker), findsNothing);
    expect(settings.doubleTapReactionEmoji, '😀');
    expect(shownEmoji(tester), '😀');
  });

  testWidgets('closing the picker keeps the reaction', (tester) async {
    await pumpSetting(
      tester,
      configure: (settings) => settings.setDoubleTapReactionEmoji('🎉'),
    );

    await tester.tap(emojiTile());
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await save(tester);

    expect(find.byType(EmojiPicker), findsNothing);
    expect(settings.doubleTapReactionEmoji, '🎉');
  });

  testWidgets('the general settings offer it in Chinese too', (tester) async {
    tester.view.physicalSize = const Size(600, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpSetting(tester, page: generalSettingsPageForTesting());

    expect(find.byType(DoubleTapReactionSetting), findsOneWidget);
    final l10n = lookupAppLocalizations(
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );
    expect(l10n.settingsDoubleTapReaction, '双击回应');
    expect(l10n.settingsDoubleTapReactionEmoji, '双击回应的 emoji');
  });
}
