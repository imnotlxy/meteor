import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

/// About the widest advance of a 20 px emoji in the common color emoji fonts.
const _colorEmojiGlyphWidth = 20 * 1.3;

void main() {
  late AppSettingsController settings;

  Future<void> pumpPhoneSizedPage(WidgetTester tester, Locale locale) async {
    final dataDir = Directory.systemTemp.createTempSync(
      'meteor_general_settings_test',
    );
    addTearDown(() => dataDir.deleteSync(recursive: true));
    settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: locale,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: generalSettingsPageForTesting(),
        ),
      ),
    );
    await tester.scrollUntilVisible(
      find.byType(SegmentedButton<EmojiSkinTone>),
      200,
    );
    await tester.pump(const Duration(milliseconds: 500));
  }

  for (final locale in const [Locale('en'), Locale('zh', 'Hans')]) {
    testWidgets(
      'skin tone segments fit one row on a 360dp phone in ${locale.languageCode}',
      (tester) async {
        await pumpPhoneSizedPage(tester, locale);

        expect(tester.takeException(), isNull);
        final button = tester.getRect(
          find.byType(SegmentedButton<EmojiSkinTone>),
        );
        expect(button.right, lessThanOrEqualTo(360));
        final glyphs = find.descendant(
          of: find.byType(SegmentedButton<EmojiSkinTone>),
          matching: find.byType(EmojiGlyph),
        );
        expect(glyphs, findsNWidgets(EmojiSkinTone.values.length));
        final glyphRects = [
          for (var i = 0; i < EmojiSkinTone.values.length; i++)
            tester.getRect(glyphs.at(i)),
        ];
        for (final rect in glyphRects) {
          expect(rect.top, glyphRects.first.top);
          expect(rect.height, glyphRects.first.height);
          expect(button.contains(rect.center), isTrue);
        }
        // The test font draws a toned emoji as two separate glyphs, so the
        // room is checked against the width of one color emoji glyph instead.
        for (final paragraph in tester.renderObjectList<RenderParagraph>(
          find.descendant(of: glyphs, matching: find.byType(RichText)),
        )) {
          expect(
            paragraph.constraints.maxWidth,
            greaterThanOrEqualTo(_colorEmojiGlyphWidth),
          );
        }
      },
    );
  }

  testWidgets('each skin tone segment is a raised hand named by its tone', (
    tester,
  ) async {
    await pumpPhoneSizedPage(tester, const Locale('en'));

    final hand = EmojiCatalog.entry('✋')!;
    for (final (tone, name) in [
      (EmojiSkinTone.none, 'Default (yellow)'),
      (EmojiSkinTone.light, 'Light'),
      (EmojiSkinTone.mediumLight, 'Medium-light'),
      (EmojiSkinTone.medium, 'Medium'),
      (EmojiSkinTone.mediumDark, 'Medium-dark'),
      (EmojiSkinTone.dark, 'Dark'),
    ]) {
      expect(find.text(hand.withSkinTone(tone)), findsOneWidget);
      expect(find.bySemanticsLabel(name), findsOneWidget);
      expect(
        find.byWidgetPredicate((w) => w is Tooltip && w.message == name),
        findsOneWidget,
      );
    }
    final button = tester.widget<SegmentedButton<EmojiSkinTone>>(
      find.byType(SegmentedButton<EmojiSkinTone>),
    );
    expect(button.showSelectedIcon, isFalse);
    expect(button.selected, {EmojiSkinTone.none});
  });

  testWidgets(
    'the read receipt and typing switches start on and save a change',
    (tester) async {
      await pumpPhoneSizedPage(tester, const Locale('en'));

      for (final (title, isOn) in [
        ('Send read receipts', () => settings.sendReadReceipts),
        ('Send typing notifications', () => settings.sendTypingNotifications),
      ]) {
        final tile = find.widgetWithText(SwitchListTile, title);
        // The settings never load here, so their progress bar keeps animating
        // and nothing settles.
        await tester.dragUntilVisible(
          tile,
          find.byType(Scrollable).first,
          const Offset(0, -200),
        );
        // Dragging stops once any of the tile shows, which may leave the
        // middle a tap lands on below the screen.
        await tester.ensureVisible(tile);
        await tester.pump();
        expect(tester.widget<SwitchListTile>(tile).value, isTrue);

        await tester.tap(tile);
        await tester.pump();

        expect(isOn(), isFalse);
        expect(tester.widget<SwitchListTile>(tile).value, isFalse);
      }
    },
  );

  testWidgets('link previews are on in unencrypted rooms and off in '
      'encrypted ones, and each switch saves a change', (tester) async {
    await pumpPhoneSizedPage(tester, const Locale('en'));

    for (final (title, isEncrypted, startsOn) in [
      ('Link previews in unencrypted rooms', false, true),
      ('Link previews in encrypted rooms', true, false),
    ]) {
      final tile = find.widgetWithText(SwitchListTile, title);
      await tester.dragUntilVisible(
        tile,
        find.byType(Scrollable).first,
        const Offset(0, -200),
      );
      await tester.ensureVisible(tile);
      await tester.pump();
      expect(tester.widget<SwitchListTile>(tile).value, startsOn);

      await tester.tap(tile);
      await tester.pump();

      expect(settings.linkPreviewsIn(encrypted: isEncrypted), !startsOn);
      expect(tester.widget<SwitchListTile>(tile).value, !startsOn);
    }
  });

  testWidgets('the link preview switches are named in Chinese', (tester) async {
    await pumpPhoneSizedPage(
      tester,
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    for (final title in ['未加密房间的链接预览', '加密房间的链接预览']) {
      final tile = find.widgetWithText(SwitchListTile, title);
      await tester.dragUntilVisible(
        tile,
        find.byType(Scrollable).first,
        const Offset(0, -200),
      );
      expect(tile, findsOneWidget);
    }
  });

  testWidgets('tapping a segment saves its skin tone', (tester) async {
    await pumpPhoneSizedPage(tester, const Locale('en'));

    await tester.tap(find.text('✋🏾'));
    await tester.pump(const Duration(milliseconds: 500));

    expect(settings.emojiSkinTone, EmojiSkinTone.mediumDark);
    final button = tester.widget<SegmentedButton<EmojiSkinTone>>(
      find.byType(SegmentedButton<EmojiSkinTone>),
    );
    expect(button.selected, {EmojiSkinTone.mediumDark});
  });

  group('the send shortcut setting', () {
    Future<void> pumpPage(WidgetTester tester, TargetPlatform platform) async {
      final dataDir = Directory.systemTemp.createTempSync(
        'meteor_general_settings_test',
      );
      addTearDown(() => dataDir.deleteSync(recursive: true));
      settings = AppSettingsController(dataDir: dataDir.path);
      addTearDown(settings.dispose);
      tester.view.physicalSize = const Size(800, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        AppSettingsScope(
          controller: settings,
          child: MaterialApp(
            theme: ThemeData(platform: platform),
            localizationsDelegates: appLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: generalSettingsPageForTesting(),
          ),
        ),
      );
    }

    final radios = find.byType(RadioListTile<SendMessageShortcut>);

    testWidgets('offers both choices on desktop and saves the pick', (
      tester,
    ) async {
      await pumpPage(tester, TargetPlatform.linux);

      expect(find.text('Send messages'), findsOne);
      expect(find.text('Enter to send, Shift+Enter for a new line'), findsOne);
      await tester.tap(find.text('Ctrl+Enter to send, Enter for a new line'));
      await tester.pump(const Duration(milliseconds: 500));

      expect(
        settings.sendMessageShortcut,
        SendMessageShortcut.primaryModifierEnter,
      );
      final group = tester.widget<RadioGroup<SendMessageShortcut>>(
        find.byType(RadioGroup<SendMessageShortcut>),
      );
      expect(group.groupValue, SendMessageShortcut.primaryModifierEnter);
    });

    testWidgets('names ⌘ on macOS', (tester) async {
      await pumpPage(tester, TargetPlatform.macOS);

      expect(find.text('⌘Enter to send, Enter for a new line'), findsOne);
    });

    testWidgets('is not offered on phones', (tester) async {
      await pumpPage(tester, TargetPlatform.android);
      expect(find.byType(SegmentedButton<EmojiSkinTone>), findsOne);

      expect(find.text('Send messages'), findsNothing);
      expect(radios, findsNothing);
    });
  });
}
