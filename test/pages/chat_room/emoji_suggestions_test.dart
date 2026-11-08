import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/unicode/emoji_catalog.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!emoji:localhost';

Map<String, Object?> _imageJson(String shortcode) => {
  'shortcode': shortcode,
  'url': 'mxc://localhost/$shortcode',
  'body': null,
  'width': null,
  'height': null,
  'mimeType': null,
  'size': null,
  'isSticker': false,
  'isEmoticon': true,
};

Map<String, Object?> _packJson(String id, String name, List<String> codes) => {
  'id': id,
  'source': id == 'user' ? 'user' : 'room',
  'displayName': name,
  'avatarUrl': null,
  'roomId': id == 'user' ? null : _roomId,
  'stateKey': id == 'user' ? null : '',
  'isEnabledGlobally': false,
  'images': [for (final code in codes) _imageJson(code)],
};

Map<String, Object?> _memberJson(String name) => {
  'userId': '@${name.toLowerCase()}:localhost',
  'displayName': name,
  'avatarUrl': null,
  'membership': 'joined',
  'role': 'user',
  'isCurrentUser': false,
  'powerLevel': 0,
  'canKick': false,
  'canBan': false,
  'canUnban': false,
  'canChangePowerLevel': false,
  'verification': 'unknown',
};

class _FakeNative extends FakeNative {
  _FakeNative()
    : super(
        responses: {
          ...chatRoomResponses,
          'room_members': {
            'members': [_memberJson('Carol')],
            'canChangePowerLevels': false,
            'maxGrantablePowerLevel': 0,
            'defaultPowerLevel': 0,
            'canNotifyRoom': false,
          },
          'image_packs': [
            _packJson('user', 'My pack', ['blobcat']),
            _packJson('room', 'Room pack', ['blobfox']),
          ],
        },
      );

  List<Map<String, Object?>> get sent => argsOf('send_message');

  int get imagePackRequests => argsOf('image_packs').length;
}

final _composer = find.byType(TextField);

TextEditingController _controller(WidgetTester tester) =>
    tester.widget<TextField>(_composer).controller!;

FocusNode _focusNode(WidgetTester tester) =>
    tester.widget<TextField>(_composer).focusNode!;

Finder _suggestion(String shortcode) => find.ancestor(
  of: find.text(':$shortcode:'),
  matching: find.byType(InkWell),
);

Future<_FakeNative> _openRoom(
  WidgetTester tester, {
  EmojiSkinTone skinTone = EmojiSkinTone.none,
  bool markdown = false,
  _FakeNative? native,
}) async {
  native ??= _FakeNative();
  MeteorNative.instanceForTesting = native;
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  await tester.runAsync(() => settings.setEmojiSkinTone(skinTone));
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
    final current = controller.text;
    final updated = current.replaceRange(cursor, cursor, character);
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

void _expectHighlighted(WidgetTester tester, String shortcode) {
  expect(
    tester.getSemantics(_suggestion(shortcode)),
    isSemantics(isButton: true, isSelected: true),
  );
}

void _expectComposer(WidgetTester tester, String text) {
  final controller = _controller(tester);
  expect(controller.text, text);
  expect(controller.selection, TextSelection.collapsed(offset: text.length));
  expect(_focusNode(tester).hasPrimaryFocus, isTrue);
}

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
    EmojiPreferences.instance.clear();
  });

  testWidgets('a colon and two characters suggest standard emoji and '
      'emoticons, and the list is announced', (tester) async {
    final semantics = tester.ensureSemantics();
    await _openRoom(tester);
    await _type(tester, 'hi :b');
    expect(find.text(':blobcat:'), findsNothing);

    await _type(tester, 'lo');
    expect(find.text(':blobcat:'), findsOneWidget);
    expect(find.text('My pack'), findsOneWidget);
    expect(find.text(':blobfox:'), findsOneWidget);
    expect(find.text('Room pack'), findsOneWidget);
    expect(find.text(':blowfish:'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'^\d+ suggestions$')), findsOneWidget);
    _expectHighlighted(tester, 'blobcat');
    semantics.dispose();
  }, variant: _desktop);

  testWidgets('no suggestions after a word, in a time or in code', (
    tester,
  ) async {
    await _openRoom(tester, markdown: true);
    for (final text in [
      'a:blo',
      'at 12:30',
      'https://x:80',
      '`:blo',
      '``a ` :blo',
      '~~~\n:blo',
      '```\ncode\n:blo',
    ]) {
      _controller(tester).clear();
      await tester.pump();
      await _type(tester, text);
      expect(
        find.textContaining(RegExp(r'^:.+:$')),
        findsNothing,
        reason: text,
      );
    }
  }, variant: _desktop);

  testWidgets('arrows and Enter pick an emoji in the default skin tone '
      'instead of sending', (tester) async {
    final semantics = tester.ensureSemantics();
    final native = await _openRoom(tester, skinTone: EmojiSkinTone.mediumDark);
    await _type(tester, 'ok :thumbs');
    _expectHighlighted(tester, 'thumbs_up');
    expect(find.text('👍🏾'), findsOneWidget);

    await _press(tester, LogicalKeyboardKey.arrowDown);
    _expectHighlighted(tester, 'thumbs_down');
    await _press(tester, LogicalKeyboardKey.arrowUp);
    _expectHighlighted(tester, 'thumbs_up');
    await _press(tester, LogicalKeyboardKey.enter);

    _expectComposer(tester, 'ok 👍🏾');
    expect(find.text(':thumbs_up:'), findsNothing);
    expect(native.sent, isEmpty);
    semantics.dispose();
  }, variant: _desktop);

  testWidgets('Tab picks, and recently used emoji come first', (tester) async {
    EmojiPreferences.instance.recentEmoji.value = const ['😏'];
    await _openRoom(tester);
    await _type(tester, ':smi');

    await _press(tester, LogicalKeyboardKey.tab);

    _expectComposer(tester, '😏');
  }, variant: _desktop);

  testWidgets('Esc closes the list until the query changes', (tester) async {
    await _openRoom(tester);
    await _type(tester, ':blob');
    await _press(tester, LogicalKeyboardKey.escape);
    expect(find.text(':blobcat:'), findsNothing);
    expect(_controller(tester).text, ':blob');

    await _type(tester, 'c');
    expect(find.text(':blobcat:'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a picked emoticon is sent as data-mx-emoticon', (tester) async {
    final native = await _openRoom(tester);
    await _type(tester, 'hi :blobf');
    await tester.tap(find.text(':blobfox:'));
    await tester.pumpAndSettle();
    _expectComposer(tester, 'hi :blobfox:');

    await _press(tester, LogicalKeyboardKey.enter);

    expect(native.sent, hasLength(1));
    expect(native.sent.single['body'], 'hi :blobfox:');
    expect(native.sent.single['formattedBody'], contains('data-mx-emoticon'));
    expect(
      native.sent.single['formattedBody'],
      contains('src="mxc://localhost/blobfox"'),
    );
  }, variant: _desktop);

  testWidgets('a typed emoticon shortcode is sent as data-mx-emoticon, and a '
      'typed standard shortcode becomes its emoji', (tester) async {
    final native = await _openRoom(tester);
    await _type(tester, 'hi :blobcat: :thumbs_up: :nothing:');
    _expectComposer(tester, 'hi :blobcat: 👍 :nothing:');

    await _press(tester, LogicalKeyboardKey.enter);

    expect(native.sent.single['body'], 'hi :blobcat: 👍 :nothing:');
    final html = native.sent.single['formattedBody']! as String;
    expect(html, contains('data-mx-emoticon'));
    expect(html, contains('src="mxc://localhost/blobcat"'));
    expect(html, isNot(contains('nothing"')));
  }, variant: _desktop);

  testWidgets('suggestions show in backticks while Markdown is off', (
    tester,
  ) async {
    await _openRoom(tester);
    await _type(tester, '`:blo');
    expect(find.text(':blobcat:'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a shortcode pasted first thing in a room is sent as '
      'data-mx-emoticon', (tester) async {
    final native = await _openRoom(tester);
    expect(native.imagePackRequests, 0);
    await tester.enterText(_composer, 'look :blobcat: now');
    await tester.pumpAndSettle();

    await _press(tester, LogicalKeyboardKey.enter);

    expect(native.imagePackRequests, 1);
    expect(native.sent.single['body'], 'look :blobcat: now');
    expect(
      native.sent.single['formattedBody'],
      contains('src="mxc://localhost/blobcat"'),
    );
  }, variant: _desktop);

  testWidgets('a room pack edited while the room is open updates the '
      'suggestions', (tester) async {
    final native = await _openRoom(tester);
    await _type(tester, ':blo');
    expect(find.text(':blobfox:'), findsOneWidget);
    expect(find.text(':blobowl:'), findsNothing);

    native.responses['image_packs'] = [
      _packJson('user', 'My pack', ['blobcat']),
      _packJson('room', 'Room pack', ['blobfox', 'blobowl']),
    ];
    native.emit('image_packs_changed', _roomId);
    await tester.pumpAndSettle();

    expect(native.imagePackRequests, 2);
    expect(find.text(':blobowl:'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a pack change before any shortcode was typed loads no packs', (
    tester,
  ) async {
    final native = await _openRoom(tester);

    native.emit('image_packs_changed', _roomId);
    native.emit('image_packs_changed');
    await tester.pumpAndSettle();

    expect(native.imagePackRequests, 0);
  }, variant: _desktop);

  testWidgets('the picker offers room packs and follows their edits', (
    tester,
  ) async {
    final native = await _openRoom(tester);
    await tester.tap(find.byTooltip('Stickers and emoji'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Emoji'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Room pack'));
    await tester.pumpAndSettle();
    expect(find.byTooltip(':blobfox:'), findsOneWidget);
    expect(find.byTooltip(':blobowl:'), findsNothing);

    native.responses['image_packs'] = [
      _packJson('user', 'My pack', ['blobcat']),
      _packJson('room', 'Room pack', ['blobfox', 'blobowl']),
    ];
    native.emit('image_packs_changed', _roomId);
    await tester.pumpAndSettle();

    expect(find.byTooltip(':blobowl:'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('a change elsewhere reloads only packs that room offers here', (
    tester,
  ) async {
    final native = await _openRoom(tester);
    await _type(tester, ':blo');
    expect(native.imagePackRequests, 1);

    native.emit('image_packs_changed', '!elsewhere:localhost');
    await tester.pumpAndSettle();
    expect(native.imagePackRequests, 1);

    native.responses['image_packs'] = [
      _packJson('user', 'My pack', ['blobcat']),
      {
        ..._packJson('global', 'Shared pack', ['blobseal']),
        'source': 'global',
        'roomId': '!elsewhere:localhost',
      },
    ];
    native.emit('image_packs_changed');
    await tester.pumpAndSettle();
    native.emit('image_packs_changed', '!elsewhere:localhost');
    await tester.pumpAndSettle();

    expect(native.imagePackRequests, 3);
    expect(find.text(':blobseal:'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('sending does not wait for packs reloading after a change', (
    tester,
  ) async {
    final native = await _openRoom(tester);
    await _type(tester, ':blo');
    final reload = Completer<Object?>();
    native.responses['image_packs'] = (Map<String, Object?> _) => reload.future;
    native.emit('image_packs_changed', _roomId);
    await tester.pump();

    await tester.enterText(_composer, 'hi :blobfox:');
    await tester.pump();
    await _press(tester, LogicalKeyboardKey.enter);

    expect(native.sent.single['formattedBody'], contains('blobfox'));
    reload.complete([]);
    await tester.pumpAndSettle();
  }, variant: _desktop);

  testWidgets('a reload overtaken by a newer one changes nothing', (
    tester,
  ) async {
    final native = await _openRoom(tester);
    await _type(tester, ':blo');
    final reloads = <Completer<Object?>>[];
    native.responses['image_packs'] = (Map<String, Object?> _) {
      final reload = Completer<Object?>();
      reloads.add(reload);
      return reload.future;
    };
    native.emit('image_packs_changed', _roomId);
    await tester.pump();
    native.emit('image_packs_changed', _roomId);
    await tester.pump();
    expect(reloads, hasLength(2));

    reloads[1].complete([
      _packJson('room', 'Room pack', ['blobfox', 'blobowl']),
    ]);
    await tester.pumpAndSettle();
    reloads[0].complete([
      _packJson('room', 'Room pack', ['blobfox']),
    ]);
    await tester.pumpAndSettle();

    expect(find.text(':blobowl:'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('sending waits for image packs still loading, in order', (
    tester,
  ) async {
    final native = _FakeNative();
    final imagePacks = native.gates['image_packs'] = Completer();
    await _openRoom(tester, native: native);
    await tester.enterText(_composer, 'first :blobfox: here');
    await tester.pump();
    await _press(tester, LogicalKeyboardKey.enter);
    await tester.enterText(_composer, 'second');
    await tester.pump();
    await _press(tester, LogicalKeyboardKey.enter);
    expect(native.sent, isEmpty);

    imagePacks.complete();
    await tester.pumpAndSettle();

    expect(
      [for (final sent in native.sent) sent['body']],
      ['first :blobfox: here', 'second'],
    );
    expect(
      native.sent.first['formattedBody'],
      contains('src="mxc://localhost/blobfox"'),
    );
  }, variant: _desktop);

  int emoticonCount(Map<String, Object?> sent) => 'data-mx-emoticon'
      .allMatches(sent['formattedBody'] as String? ?? '')
      .length;

  testWidgets('only shortcodes outside Markdown code, links and URLs become '
      'emoticons', (tester) async {
    final native = await _openRoom(tester, markdown: true);
    await tester.enterText(
      _composer,
      ':blobcat: `:blobcat:` https://example.com/:blobcat: '
      '[:blobcat:](https://example.com)',
    );
    await tester.pumpAndSettle();
    await _press(tester, LogicalKeyboardKey.enter);

    expect(emoticonCount(native.sent.single), 1);
    expect(
      native.sent.single['formattedBody'],
      startsWith('<img data-mx-emoticon src="mxc://localhost/blobcat"'),
    );
  }, variant: _desktop);

  testWidgets('a picked emoticon that was deleted again leaves other '
      'occurrences as text', (tester) async {
    final native = await _openRoom(tester, markdown: true);
    await _type(tester, '`:blobcat:` :blobf');
    await tester.tap(find.text(':blobfox:'));
    await tester.pumpAndSettle();
    await _type(tester, ' `:blobfox:`');
    _controller(tester).text = '`:blobcat:` `:blobfox:`';
    await tester.pumpAndSettle();

    await _press(tester, LogicalKeyboardKey.enter);

    expect(native.sent.single['body'], '`:blobcat:` `:blobfox:`');
    expect(emoticonCount(native.sent.single), 0);
  }, variant: _desktop);

  testWidgets('without Markdown, backticks are text and do not keep '
      'shortcodes from becoming emoticons', (tester) async {
    final native = await _openRoom(tester);
    await tester.enterText(
      _composer,
      ':blobcat: `:blobcat:` https://example.com/:blobcat:',
    );
    await tester.pumpAndSettle();
    await _press(tester, LogicalKeyboardKey.enter);

    expect(emoticonCount(native.sent.single), 2);
  }, variant: _desktop);

  testWidgets('suggestions wait while the IME composes and come back on '
      'commit', (tester) async {
    await _openRoom(tester);
    await _type(tester, 'hi :thu');
    expect(find.text(':thumbs_up:'), findsOneWidget);

    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'hi :thum',
        selection: TextSelection.collapsed(offset: 8),
        composing: TextRange(start: 3, end: 8),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(':thumbs_up:'), findsNothing);
    await _press(tester, LogicalKeyboardKey.enter);
    expect(_controller(tester).text, 'hi :thum');

    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'hi :thum',
        selection: TextSelection.collapsed(offset: 8),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(':thumbs_up:'), findsOneWidget);
  }, variant: _desktop);

  Future<void> undo(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  for (final settled in [false, true]) {
    testWidgets('undo turns a replaced shortcode back, once '
        '(${settled ? 'after' : 'before'} the undo history settled)', (
      tester,
    ) async {
      await _openRoom(tester);
      await _type(tester, 'ok');
      await tester.pump(const Duration(seconds: 1));
      await _type(tester, ' :thumbs_up:');
      _expectComposer(tester, 'ok 👍');
      if (settled) {
        await tester.pump(const Duration(seconds: 1));
      }

      await undo(tester);
      _expectComposer(tester, 'ok :thumbs_up:');
      await tester.pump(const Duration(seconds: 1));

      await undo(tester);
      expect(_controller(tester).text, isNot(contains('👍')));
      expect(_controller(tester).text, isNot('ok :thumbs_up:'));
    }, variant: _desktop);
  }

  testWidgets('a shortcode turned back by undo stays as typed', (tester) async {
    final native = await _openRoom(tester);
    await _type(tester, 'ok :thumbs_up:');
    await undo(tester);
    await _type(tester, ' fine');
    _expectComposer(tester, 'ok :thumbs_up: fine');

    await _press(tester, LogicalKeyboardKey.enter);
    expect(native.sent.single['body'], 'ok :thumbs_up: fine');
  }, variant: _desktop);

  testWidgets('mentions and emoji suggestions take turns', (tester) async {
    await _openRoom(tester);
    await _type(tester, '@car');
    expect(find.text('Carol'), findsOneWidget);

    await _type(tester, ' :blob');
    expect(find.text('Carol'), findsNothing);
    expect(find.text(':blobcat:'), findsOneWidget);

    await _press(tester, LogicalKeyboardKey.enter);
    await _type(tester, ' @car');
    expect(find.text(':blobcat:'), findsNothing);
    expect(find.text('Carol'), findsOneWidget);
    await _press(tester, LogicalKeyboardKey.enter);
    _expectComposer(tester, '@car :blobcat: @Carol ');
  }, variant: _desktop);
}
