import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!commands:localhost';

class _FakeNative extends FakeNative {
  _FakeNative() : super(responses: {...chatRoomResponses});

  List<Map<String, Object?>> get sent => argsOf('send_message');
}

final _composer = find.byType(TextField);

TextEditingController _controller(WidgetTester tester) =>
    tester.widget<TextField>(_composer).controller!;

Finder _command(String trigger) =>
    find.ancestor(of: find.text(trigger), matching: find.byType(InkWell));

Future<_FakeNative> _openRoom(
  WidgetTester tester, {
  bool markdown = false,
  String? threadRootEventId,
}) async {
  final native = _FakeNative();
  MeteorNative.instanceForTesting = native;
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  if (markdown) {
    await tester.runAsync(() => settings.setTreatMessagesAsMarkdown(true));
  }
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        theme: ThemeData(platform: TargetPlatform.linux),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Room',
          threadRootEventId: threadRootEventId,
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              FakeTimeline(
                messages: [
                  ChatMessage(
                    id: 'id0',
                    eventId: r'$event0',
                    senderId: '@bob:localhost',
                    senderName: 'bob',
                    body: 'hello',
                    timestamp: DateTime(2026, 11, 3),
                  ),
                  ChatMessage(
                    id: 'id1',
                    eventId: r'$mine',
                    senderId: '@me:localhost',
                    senderName: 'me',
                    body: 'original',
                    timestamp: DateTime(2026, 11, 3, 1),
                    isMe: true,
                    canEdit: true,
                  ),
                ],
              ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.showKeyboard(_composer);
  return native;
}

/// Types [text] one character at a time, as a keyboard does.
Future<void> _type(WidgetTester tester, String text) async {
  for (final character in text.characters) {
    final controller = _controller(tester);
    final cursor = controller.selection.baseOffset;
    final updated = controller.text.replaceRange(cursor, cursor, character);
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: updated,
        selection: TextSelection.collapsed(offset: cursor + character.length),
      ),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

Future<void> _clear(WidgetTester tester) async {
  tester.testTextInput.updateEditingValue(TextEditingValue.empty);
  await tester.pumpAndSettle();
}

void _expectHighlighted(WidgetTester tester, String trigger) {
  expect(
    tester.getSemantics(_command(trigger)),
    isSemantics(isButton: true, isSelected: true),
  );
}

void _expectComposer(WidgetTester tester, String text) {
  final controller = _controller(tester);
  expect(controller.text, text);
  expect(controller.selection, TextSelection.collapsed(offset: text.length));
}

const _allTriggers = ['/me', '/shrug', '/spoiler', '/md', '/plain'];

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  testWidgets('a slash lists every command with what it does, filtered as '
      'the name is typed, and the list is announced', (tester) async {
    final semantics = tester.ensureSemantics();
    await _openRoom(tester);
    await _type(tester, '/');
    for (final trigger in _allTriggers) {
      expect(_command(trigger), findsOneWidget, reason: trigger);
    }
    expect(find.text('Send the message as a spoiler'), findsOneWidget);
    expect(find.bySemanticsLabel('5 suggestions'), findsOneWidget);
    expect(
      find.bySemanticsLabel('Command /spoiler: Send the message as a spoiler'),
      findsOneWidget,
    );
    _expectHighlighted(tester, '/me');

    await _type(tester, 's');
    expect(_command('/me'), findsNothing);
    expect(_command('/shrug'), findsOneWidget);
    expect(_command('/spoiler'), findsOneWidget);

    await _type(tester, 'x');
    expect(_command('/shrug'), findsNothing);
    expect(_command('/spoiler'), findsNothing);
    semantics.dispose();
  }, variant: _desktop);

  testWidgets('arrows, Enter and Tab pick a command instead of sending, and '
      'Esc closes the list until the query changes', (tester) async {
    final semantics = tester.ensureSemantics();
    final native = await _openRoom(tester);
    await _type(tester, '/s');
    _expectHighlighted(tester, '/shrug');
    await _press(tester, LogicalKeyboardKey.arrowDown);
    _expectHighlighted(tester, '/spoiler');
    await _press(tester, LogicalKeyboardKey.arrowDown);
    _expectHighlighted(tester, '/shrug');
    await _press(tester, LogicalKeyboardKey.arrowUp);
    _expectHighlighted(tester, '/spoiler');

    await _press(tester, LogicalKeyboardKey.enter);
    _expectComposer(tester, '/spoiler ');
    expect(_command('/shrug'), findsNothing);
    expect(native.sent, isEmpty);

    await _clear(tester);
    await _type(tester, '/pl');
    await _press(tester, LogicalKeyboardKey.tab);
    _expectComposer(tester, '/plain ');

    await _clear(tester);
    await _type(tester, '/m');
    await _press(tester, LogicalKeyboardKey.escape);
    expect(_command('/md'), findsNothing);
    expect(_controller(tester).text, '/m');
    await _type(tester, 'd');
    expect(_command('/md'), findsOneWidget);
    expect(native.sent, isEmpty);
    semantics.dispose();
  }, variant: _desktop);

  testWidgets('tapping a command keeps what follows the name', (tester) async {
    await _openRoom(tester);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '/sh who knows',
        selection: TextSelection.collapsed(offset: 3),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(_command('/shrug'));
    await tester.pumpAndSettle();
    expect(_controller(tester).text, '/shrug who knows');
    expect(
      _controller(tester).selection,
      const TextSelection.collapsed(offset: 7),
    );
  }, variant: _desktop);

  testWidgets('a screen reader tap on a command inserts it', (tester) async {
    final semantics = tester.ensureSemantics();
    final native = await _openRoom(tester);
    await _type(tester, '/sp');
    tester.semantics.tap(
      find.semantics.byLabel('Command /spoiler: Send the message as a spoiler'),
    );
    await tester.pumpAndSettle();
    _expectComposer(tester, '/spoiler ');
    expect(native.sent, isEmpty);
    semantics.dispose();
  }, variant: _desktop);

  testWidgets('Esc keeps the list closed while the IME composes and commits '
      'the same name', (tester) async {
    await _openRoom(tester);
    await _type(tester, '/s');
    await _press(tester, LogicalKeyboardKey.escape);
    expect(_command('/shrug'), findsNothing);

    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '/s',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 1, end: 2),
      ),
    );
    await tester.pumpAndSettle();
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '/s',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await tester.pumpAndSettle();
    expect(_command('/shrug'), findsNothing);

    await _type(tester, 'h');
    expect(_command('/shrug'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('no list mid-text, after a second slash, while the IME '
      'composes, or while editing', (tester) async {
    await _openRoom(tester);
    for (final text in ['hi /', ' /', '//', '/me ']) {
      await _clear(tester);
      await _type(tester, text);
      expect(_command('/shrug'), findsNothing, reason: text);
    }

    await _clear(tester);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '/s',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 1, end: 2),
      ),
    );
    await tester.pumpAndSettle();
    expect(_command('/shrug'), findsNothing);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '/s',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await tester.pumpAndSettle();
    expect(_command('/shrug'), findsOneWidget);

    await _clear(tester);
    await tester.tap(
      find.textContaining('original').first,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.text('Editing message'), findsOneWidget);
    await tester.showKeyboard(_composer);
    await _clear(tester);
    await _type(tester, '/s');
    expect(_command('/shrug'), findsNothing);
  }, variant: _desktop);

  testWidgets('each command sends its content', (tester) async {
    final native = await _openRoom(tester);
    Future<Map<String, Object?>> send(String text) async {
      await _clear(tester);
      await _type(tester, text);
      await _press(tester, LogicalKeyboardKey.escape);
      await _press(tester, LogicalKeyboardKey.enter);
      return native.sent.last;
    }

    final emote = await send('/me waves');
    expect(emote['body'], 'waves');
    expect(emote['isEmote'], isTrue);

    final shrug = await send('/shrug fine');
    expect(shrug['body'], r'¯\_(ツ)_/¯ fine');
    expect(shrug['formattedBody'], isNull);
    expect(shrug['isEmote'], isFalse);

    final spoiler = await send('/spoiler secret');
    expect(spoiler['body'], '[Spoiler]');
    expect(spoiler['formattedBody'], '<span data-mx-spoiler>secret</span>');

    final markdown = await send('/md **bold**');
    expect(markdown['body'], '**bold**');
    expect(markdown['formattedBody'], '<strong>bold</strong>');

    final escaped = await send('//shrug');
    expect(escaped['body'], '/shrug');
    expect(escaped['formattedBody'], isNull);

    final unknown = await send('/foo bar');
    expect(unknown['body'], '/foo bar');
    expect(unknown['isEmote'], isFalse);
  }, variant: _desktop);

  testWidgets('/plain overrides the Markdown setting', (tester) async {
    final native = await _openRoom(tester, markdown: true);
    await _type(tester, '**on**');
    await _press(tester, LogicalKeyboardKey.enter);
    expect(native.sent.last['formattedBody'], '<strong>on</strong>');

    await _type(tester, '/plain **off**');
    await _press(tester, LogicalKeyboardKey.enter);
    expect(native.sent.last['body'], '**off**');
    expect(native.sent.last['formattedBody'], isNull);
  }, variant: _desktop);

  testWidgets('commands work in a thread and as a reply', (tester) async {
    final native = await _openRoom(tester, threadRootEventId: r'$event0');
    await tester.tap(
      find.textContaining('hello').first,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();
    await tester.showKeyboard(_composer);
    await _type(tester, '/spoiler hidden');
    await _press(tester, LogicalKeyboardKey.enter);

    final sent = native.sent.single;
    expect(sent['threadRootEventId'], r'$event0');
    expect(sent['replyToEventId'], r'$event0');
    expect(sent['formattedBody'], '<span data-mx-spoiler>hidden</span>');
  }, variant: _desktop);
}
