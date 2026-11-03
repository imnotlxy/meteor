import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/composer_key_handler.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/shortcuts/shortcuts_help_dialog.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

/// A composer wired like the chat room's, reading the send shortcut from
/// [settings] at key time.
class _Harness {
  final controller = FormattingTextEditingController(text: 'hello');
  late final FocusNode focusNode;
  late final AppSettingsController settings;
  late BuildContext _context;
  int sends = 0;

  _Harness() {
    final dataDir = Directory.systemTemp.createTempSync('meteor_send_shortcut');
    addTearDown(() => dataDir.deleteSync(recursive: true));
    settings = AppSettingsController(dataDir: dataDir.path);
    focusNode = FocusNode(
      onKeyEvent: ComposerKeyHandler(
        controller: controller,
        onSend: () => sends++,
        onFormatAction: (_) {},
        onCancel: () => false,
        enterAction: (event) => messageEnterActionIn(_context, event),
      ).handle,
    );
    addTearDown(() {
      controller.dispose();
      focusNode.dispose();
      settings.dispose();
    });
  }

  Future<void> pump(
    WidgetTester tester,
    TargetPlatform platform,
    SendMessageShortcut shortcut,
  ) async {
    settings.setSendMessageShortcut(shortcut).ignore();
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          theme: ThemeData(platform: platform),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                _context = context;
                return TextField(
                  controller: controller,
                  focusNode: focusNode,
                  maxLines: 3,
                  keyboardType: TextInputType.multiline,
                );
              },
            ),
          ),
        ),
      ),
    );
    focusNode.requestFocus();
    await tester.pump();
  }
}

/// Presses Enter with [modifier] held and reports whether the composer took
/// the key; a key it leaves alone goes on to the platform text input, which
/// starts the new line.
Future<bool> _pressEnter(
  WidgetTester tester, [
  LogicalKeyboardKey? modifier,
  LogicalKeyboardKey enter = LogicalKeyboardKey.enter,
]) async {
  if (modifier != null) {
    await tester.sendKeyDownEvent(modifier);
  }
  final handled = await tester.sendKeyEvent(enter);
  if (modifier != null) {
    await tester.sendKeyUpEvent(modifier);
  }
  await tester.pump();
  return handled;
}

/// Presses or releases [modifier]. The event simulator has no AltGr, so it
/// goes straight to the keyboard state as the right Alt key of a Linux
/// layout that has it.
Future<void> _setModifier(
  WidgetTester tester,
  LogicalKeyboardKey modifier, {
  required bool down,
}) async {
  if (modifier != LogicalKeyboardKey.altGraph) {
    await (down
        ? tester.sendKeyDownEvent(modifier)
        : tester.sendKeyUpEvent(modifier));
    return;
  }
  HardwareKeyboard.instance.handleKeyEvent(
    down
        ? const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.altRight,
            logicalKey: LogicalKeyboardKey.altGraph,
            timeStamp: Duration.zero,
          )
        : const KeyUpEvent(
            physicalKey: PhysicalKeyboardKey.altRight,
            logicalKey: LogicalKeyboardKey.altGraph,
            timeStamp: Duration.zero,
          ),
  );
}

/// Like [_pressEnter] with every key of [modifiers] held.
Future<bool> _pressEnterHolding(
  WidgetTester tester,
  List<LogicalKeyboardKey> modifiers,
) async {
  for (final modifier in modifiers) {
    await _setModifier(tester, modifier, down: true);
  }
  final handled = await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  for (final modifier in modifiers.reversed) {
    await _setModifier(tester, modifier, down: false);
  }
  await tester.pump();
  return handled;
}

const _shift = LogicalKeyboardKey.shiftLeft;
const _control = LogicalKeyboardKey.controlLeft;
const _command = LogicalKeyboardKey.metaLeft;
const _alt = LogicalKeyboardKey.altLeft;

void main() {
  group('with Enter to send', () {
    for (final (name, modifier) in [
      ('Enter', null),
      ('Ctrl+Enter', _control),
    ]) {
      testWidgets('$name sends', (tester) async {
        final harness = _Harness();
        await harness.pump(
          tester,
          TargetPlatform.linux,
          SendMessageShortcut.enter,
        );

        expect(await _pressEnter(tester, modifier), isTrue);
        expect(harness.sends, 1);
      });
    }

    testWidgets('Shift+Enter starts a new line', (tester) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.linux,
        SendMessageShortcut.enter,
      );

      expect(await _pressEnter(tester, _shift), isFalse);
      expect(harness.sends, 0);
    });

    testWidgets('⌘+Enter sends on macOS', (tester) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.macOS,
        SendMessageShortcut.enter,
      );

      expect(await _pressEnter(tester, _command), isTrue);
      expect(await _pressEnter(tester, _shift), isFalse);
      expect(harness.sends, 1);
    });
    testWidgets('Enter with Alt or AltGr held does not send', (tester) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.linux,
        SendMessageShortcut.enter,
      );

      expect(await _pressEnterHolding(tester, [_alt]), isFalse);
      expect(
        await _pressEnterHolding(tester, [LogicalKeyboardKey.altGraph]),
        isFalse,
      );
      expect(await _pressEnterHolding(tester, [_control, _shift]), isFalse);
      expect(harness.sends, 0);
    });

    testWidgets('holding Enter sends once and consumes the repeats', (
      tester,
    ) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.linux,
        SendMessageShortcut.enter,
      );

      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter), isTrue);
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter), isTrue);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      expect(harness.sends, 1);
    });
  });

  group('with Ctrl+Enter to send', () {
    for (final (name, modifier) in [('Enter', null), ('Shift+Enter', _shift)]) {
      testWidgets('$name starts a new line', (tester) async {
        final harness = _Harness();
        await harness.pump(
          tester,
          TargetPlatform.linux,
          SendMessageShortcut.primaryModifierEnter,
        );

        expect(await _pressEnter(tester, modifier), isFalse);
        expect(harness.sends, 0);
      });
    }

    testWidgets('Ctrl+Enter sends, also from the numeric keypad', (
      tester,
    ) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.linux,
        SendMessageShortcut.primaryModifierEnter,
      );

      expect(await _pressEnter(tester, _control), isTrue);
      expect(
        await _pressEnter(tester, _control, LogicalKeyboardKey.numpadEnter),
        isTrue,
      );
      expect(
        await _pressEnter(tester, null, LogicalKeyboardKey.numpadEnter),
        isFalse,
      );
      expect(harness.sends, 2);
    });

    testWidgets('Ctrl+Enter with another modifier held does not send', (
      tester,
    ) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.linux,
        SendMessageShortcut.primaryModifierEnter,
      );

      expect(await _pressEnterHolding(tester, [_control, _alt]), isFalse);
      expect(
        await _pressEnterHolding(tester, [
          _control,
          LogicalKeyboardKey.altGraph,
        ]),
        isFalse,
      );
      expect(await _pressEnterHolding(tester, [_control, _shift]), isFalse);
      expect(harness.sends, 0);
      expect(await _pressEnterHolding(tester, [_control]), isTrue);
      expect(harness.sends, 1);
    });

    testWidgets('on macOS ⌘+Option+Enter and ⌘+Ctrl+Enter do not send', (
      tester,
    ) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.macOS,
        SendMessageShortcut.primaryModifierEnter,
      );

      expect(await _pressEnterHolding(tester, [_command, _alt]), isFalse);
      expect(await _pressEnterHolding(tester, [_command, _control]), isFalse);
      expect(harness.sends, 0);
    });

    testWidgets('on macOS ⌘+Enter sends and Ctrl+Enter does not', (
      tester,
    ) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.macOS,
        SendMessageShortcut.primaryModifierEnter,
      );

      expect(await _pressEnter(tester, _control), isFalse);
      expect(await _pressEnter(tester), isFalse);
      expect(harness.sends, 0);
      expect(await _pressEnter(tester, _command), isTrue);
      expect(harness.sends, 1);
    });

    testWidgets('a phone keeps Enter sending from a hardware keyboard', (
      tester,
    ) async {
      final harness = _Harness();
      await harness.pump(
        tester,
        TargetPlatform.android,
        SendMessageShortcut.primaryModifierEnter,
      );

      expect(await _pressEnter(tester), isTrue);
      expect(await _pressEnter(tester, _shift), isFalse);
      expect(harness.sends, 1);
    });
  });

  testWidgets('a changed setting applies to an open composer', (tester) async {
    final harness = _Harness();
    await harness.pump(tester, TargetPlatform.linux, SendMessageShortcut.enter);

    harness.settings
        .setSendMessageShortcut(SendMessageShortcut.primaryModifierEnter)
        .ignore();

    expect(await _pressEnter(tester), isFalse);
    expect(harness.sends, 0);
  });

  for (final shortcut in SendMessageShortcut.values) {
    testWidgets('while an IME composes neither Enter nor Ctrl+Enter sends '
        '(${shortcut.name})', (tester) async {
      final harness = _Harness();
      await harness.pump(tester, TargetPlatform.linux, shortcut);
      harness.controller.value = const TextEditingValue(
        text: 'nihao',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      );

      expect(await _pressEnter(tester), isFalse);
      expect(await _pressEnter(tester, _control), isFalse);
      expect(await _pressEnter(tester, _shift), isFalse);
      expect(harness.sends, 0);
      expect(harness.controller.text, 'nihao');
    });
  }

  group('the shortcuts help', () {
    Future<void> openHelp(
      WidgetTester tester,
      TargetPlatform platform,
      SendMessageShortcut shortcut,
    ) async {
      final dataDir = Directory.systemTemp.createTempSync('meteor_help');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final settings = AppSettingsController(dataDir: dataDir.path);
      addTearDown(settings.dispose);
      settings.setSendMessageShortcut(shortcut).ignore();
      await tester.pumpWidget(
        AppSettingsScope(
          controller: settings,
          child: MaterialApp(
            theme: ThemeData(platform: platform),
            localizationsDelegates: appLocalizationsDelegates,
            supportedLocales: appSupportedLocales,
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => showShortcutsHelpDialog(context),
                child: const Text('help'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('help'));
      await tester.pumpAndSettle();
    }

    String keysOf(WidgetTester tester, String description) {
      final row = find.ancestor(
        of: find.text(description),
        matching: find.byType(Row),
      );
      return tester
          .widgetList<Text>(
            find.descendant(of: row.first, matching: find.byType(Text)),
          )
          .map((text) => text.data)
          .firstWhere((data) => data != description)!;
    }

    for (final (platform, shortcut, send, newLine) in [
      (TargetPlatform.linux, SendMessageShortcut.enter, 'Enter', 'Shift+Enter'),
      (
        TargetPlatform.linux,
        SendMessageShortcut.primaryModifierEnter,
        'Ctrl+Enter',
        'Enter',
      ),
      (TargetPlatform.macOS, SendMessageShortcut.enter, 'Enter', '⇧Enter'),
      (
        TargetPlatform.macOS,
        SendMessageShortcut.primaryModifierEnter,
        '⌘Enter',
        'Enter',
      ),
    ]) {
      testWidgets('lists $send to send and $newLine for a new line '
          '(${platform.name}, ${shortcut.name})', (tester) async {
        await openHelp(tester, platform, shortcut);

        expect(keysOf(tester, 'Send'), send);
        expect(keysOf(tester, 'New line'), newLine);
      });
    }

    for (final (platform, room, unreadRoom, replyKeys) in [
      (TargetPlatform.linux, 'Alt+↑ ↓', 'Alt+Shift+↑ ↓', 'Ctrl+↑ ↓'),
      (TargetPlatform.macOS, '⌥⌘↑ ↓', '⌥⇧⌘↑ ↓', '⌘↑ ↓'),
    ]) {
      testWidgets('lists the room and message navigation keys '
          '(${platform.name})', (tester) async {
        await openHelp(tester, platform, SendMessageShortcut.enter);

        expect(keysOf(tester, 'Previous or next room'), room);
        expect(
          keysOf(tester, 'Previous or next room with unread messages'),
          unreadRoom,
        );
        expect(
          keysOf(tester, 'Reply to the previous or next message'),
          replyKeys,
        );
        expect(
          keysOf(tester, 'Edit your last message, in an empty message field'),
          '↑',
        );
      });
    }
  });
}
