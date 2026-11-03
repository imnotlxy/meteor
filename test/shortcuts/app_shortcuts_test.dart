import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/composer_key_handler.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

/// A stand-in for the chat room: a composer wired like the real one, under
/// the app-wide bindings and actions recording what fired.
class _Harness {
  final controller = FormattingTextEditingController(text: 'hello world');
  late final FocusNode composerFocus;
  final buttonFocus = FocusNode();
  final formatActions = <FormatAction>[];
  final fired = <Type>[];
  int sends = 0;
  bool hasReply = false;
  int cancels = 0;

  _Harness() {
    composerFocus = FocusNode(
      onKeyEvent: ComposerKeyHandler(
        controller: controller,
        onSend: () => sends++,
        onFormatAction: formatActions.add,
        onCancel: () {
          if (!hasReply) return false;
          hasReply = false;
          cancels++;
          return true;
        },
        enterAction: (event) => messageEnterAction(
          event,
          SendMessageShortcut.enter,
          TargetPlatform.linux,
        ),
      ).handle,
    );
  }

  void dispose() {
    controller.dispose();
    composerFocus.dispose();
    buttonFocus.dispose();
  }

  Action<Intent> _record<T extends Intent>({bool Function()? enabledWhen}) {
    return AppShortcutAction<T>(
      onInvoke: () => fired.add(T),
      enabledWhen: enabledWhen,
    );
  }

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.linux),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        builder: (context, child) => AppShortcuts(child: child!),
        home: Scaffold(
          body: Actions(
            actions: {
              OpenRoomSwitcherIntent: _record<OpenRoomSwitcherIntent>(),
              SearchRoomMessagesIntent: _record<SearchRoomMessagesIntent>(),
              ShowShortcutsHelpIntent: _record<ShowShortcutsHelpIntent>(),
              FocusComposerIntent: AppShortcutAction<FocusComposerIntent>(
                onInvoke: () {
                  fired.add(FocusComposerIntent);
                  composerFocus.requestFocus();
                },
                enabledWhen: () => !composerFocus.hasPrimaryFocus,
              ),
            },
            child: Builder(
              builder: (context) => Column(
                children: [
                  TextField(controller: controller, focusNode: composerFocus),
                  TextButton(
                    focusNode: buttonFocus,
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (context) => const AlertDialog(
                        content: TextField(autofocus: true),
                      ),
                    ),
                    child: const Text('open dialog'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _pressPrimary(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

void main() {
  late _Harness harness;

  setUp(() => harness = _Harness());
  tearDown(() => harness.dispose());

  Future<void> focusComposer(WidgetTester tester) async {
    await harness.pump(tester);
    harness.composerFocus.requestFocus();
    await tester.pump();
  }

  group('Ctrl+K in the composer', () {
    testWidgets('formats a link when text is selected', (tester) async {
      await focusComposer(tester);
      harness.controller.selection = const TextSelection(
        baseOffset: 0,
        extentOffset: 5,
      );

      await _pressPrimary(tester, LogicalKeyboardKey.keyK);

      expect(harness.formatActions, [FormatAction.link]);
      expect(harness.fired, isEmpty);
    });

    testWidgets('opens the room switcher without a selection', (tester) async {
      await focusComposer(tester);
      harness.controller.selection = const TextSelection.collapsed(offset: 3);

      await _pressPrimary(tester, LogicalKeyboardKey.keyK);

      expect(harness.formatActions, isEmpty);
      expect(harness.fired, [OpenRoomSwitcherIntent]);
    });
  });

  testWidgets('formatting shortcuts fire exactly once', (tester) async {
    await focusComposer(tester);
    harness.controller.selection = const TextSelection(
      baseOffset: 0,
      extentOffset: 5,
    );

    await _pressPrimary(tester, LogicalKeyboardKey.keyB);
    await _pressPrimary(tester, LogicalKeyboardKey.keyI);

    expect(harness.formatActions, [FormatAction.bold, FormatAction.italic]);
    expect(harness.fired, isEmpty);
  });

  testWidgets('Ctrl+F searches the room from the composer', (tester) async {
    await focusComposer(tester);

    await _pressPrimary(tester, LogicalKeyboardKey.keyF);

    expect(harness.fired, [SearchRoomMessagesIntent]);
  });

  group('while an IME composes', () {
    void startComposing() {
      harness.controller.value = const TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
    }

    testWidgets('Enter does not send', (tester) async {
      await focusComposer(tester);
      startComposing();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);

      expect(harness.sends, 0);
    });

    testWidgets('shortcuts stand back', (tester) async {
      await focusComposer(tester);
      startComposing();

      await _pressPrimary(tester, LogicalKeyboardKey.keyK);
      await _pressPrimary(tester, LogicalKeyboardKey.keyF);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);

      expect(harness.fired, isEmpty);
      expect(harness.formatActions, isEmpty);
    });

    testWidgets('Enter sends once the text is committed', (tester) async {
      await focusComposer(tester);
      startComposing();
      harness.controller.value = const TextEditingValue(
        text: '你',
        selection: TextSelection.collapsed(offset: 1),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);

      expect(harness.sends, 1);
    });
  });

  testWidgets('Shift+Enter does not send', (tester) async {
    await focusComposer(tester);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

    expect(harness.sends, 0);
  });

  group('Esc', () {
    testWidgets('returns to the composer from elsewhere', (tester) async {
      await harness.pump(tester);
      harness.buttonFocus.requestFocus();
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      expect(harness.composerFocus.hasPrimaryFocus, isTrue);
      expect(harness.fired, [FocusComposerIntent]);
    });

    testWidgets('cancels a reply before anything else', (tester) async {
      await focusComposer(tester);
      harness.hasReply = true;

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);

      expect(harness.cancels, 1);
      expect(harness.fired, isEmpty);
    });
  });

  group('? opens the help', () {
    Future<void> pressQuestionMark(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.slash, character: '?');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.slash);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
    }

    testWidgets('outside text fields', (tester) async {
      await harness.pump(tester);
      harness.buttonFocus.requestFocus();
      await tester.pump();

      await pressQuestionMark(tester);

      expect(harness.fired, [ShowShortcutsHelpIntent]);
    });

    testWidgets('but is typed into the composer', (tester) async {
      await focusComposer(tester);

      await pressQuestionMark(tester);

      expect(harness.fired, isEmpty);
    });
  });

  testWidgets('a dialog keeps the page shortcuts from firing', (tester) async {
    await harness.pump(tester);
    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    await _pressPrimary(tester, LogicalKeyboardKey.keyK);
    await _pressPrimary(tester, LogicalKeyboardKey.keyF);
    await _pressPrimary(tester, LogicalKeyboardKey.slash);

    expect(harness.fired, isEmpty);
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(harness.fired, isEmpty);
  });

  test('macOS binds Cmd instead of Ctrl', () {
    final bindings = appShortcutBindings(TargetPlatform.macOS);
    final switcher = bindings.entries.singleWhere(
      (entry) => entry.value is OpenRoomSwitcherIntent,
    );
    expect(
      switcher.key,
      isA<SingleActivator>()
          .having((a) => a.trigger, 'trigger', LogicalKeyboardKey.keyK)
          .having((a) => a.meta, 'meta', isTrue)
          .having((a) => a.control, 'control', isFalse),
    );
    expect(
      bindings.keys.whereType<SingleActivator>().where((a) => a.control),
      isEmpty,
    );
  });

  group('room switching keys', () {
    SingleActivator activatorOf(
      TargetPlatform platform, {
      required bool forward,
      bool unreadOnly = false,
    }) {
      return appShortcutBindings(platform).entries
              .singleWhere(
                (entry) =>
                    entry.value is SwitchRoomIntent &&
                    (entry.value as SwitchRoomIntent).forward == forward &&
                    (entry.value as SwitchRoomIntent).unreadOnly == unreadOnly,
              )
              .key
          as SingleActivator;
    }

    test('are Alt+arrows on Linux and Windows', () {
      for (final platform in [TargetPlatform.linux, TargetPlatform.windows]) {
        final next = activatorOf(platform, forward: true);
        expect(next.trigger, LogicalKeyboardKey.arrowDown);
        expect(
          (next.alt, next.meta, next.control, next.shift),
          (true, false, false, false),
        );
        final previousUnread = activatorOf(
          platform,
          forward: false,
          unreadOnly: true,
        );
        expect(previousUnread.trigger, LogicalKeyboardKey.arrowUp);
        expect((previousUnread.alt, previousUnread.shift), (true, true));
        expect(roomSwitchShortcutLabel('↑ ↓', platform), 'Alt+↑ ↓');
      }
    });

    test('leave Option+arrows to text editing on macOS', () {
      final bindings = appShortcutBindings(TargetPlatform.macOS);
      expect(
        bindings.keys.whereType<SingleActivator>().where(
          (activator) => activator.alt && !activator.meta,
        ),
        isEmpty,
      );
      final next = activatorOf(TargetPlatform.macOS, forward: true);
      expect((next.alt, next.meta), (true, true));
      expect(
        roomSwitchShortcutLabel('↑ ↓', TargetPlatform.macOS, shift: true),
        '⌥⇧⌘↑ ↓',
      );
    });
  });

  testWidgets('Alt+↑ still moves the caret where nothing switches rooms', (
    tester,
  ) async {
    await harness.pump(tester);
    harness.composerFocus.requestFocus();
    harness.controller.selection = const TextSelection.collapsed(offset: 5);
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();

    expect(
      harness.controller.selection,
      const TextSelection.collapsed(offset: 0),
    );
  });

  testWidgets('Ctrl+↑ and ↓ reply to adjacent messages from the composer', (
    tester,
  ) async {
    final replyMoves = <bool>[];
    await harness.pump(tester);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.linux),
        builder: (context, child) => AppShortcuts(child: child!),
        home: Scaffold(
          body: Actions(
            actions: {
              ReplyToAdjacentMessageIntent:
                  AppShortcutAction<ReplyToAdjacentMessageIntent>.withIntent(
                    onInvoke: (intent) => replyMoves.add(intent.older),
                  ),
            },
            child: TextField(
              controller: harness.controller,
              focusNode: harness.composerFocus,
            ),
          ),
        ),
      ),
    );
    harness.composerFocus.requestFocus();
    await tester.pump();

    await _pressPrimary(tester, LogicalKeyboardKey.arrowUp);
    await _pressPrimary(tester, LogicalKeyboardKey.arrowDown);

    expect(replyMoves, [true, false]);
  });
}
