import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!mentions:localhost';

/// More members match "car" than the list shows, and the shown ones overflow
/// its height, so the highlight has to scroll.
const _memberNames = ['Carol', 'Carlos', 'Caroline', 'Carmen', 'Carla', 'Carl'];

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

/// Answers hub commands with an empty success, serves [_memberNames] as the
/// room members and counts sent messages.
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  int sends = 0;

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'send_message' || name == 'edit_message') {
      sends++;
    }
    final json = switch (name) {
      'knock_requests' => jsonEncode({
        'roomId': _roomId,
        'requests': <Object>[],
      }),
      'own_membership' => jsonEncode({
        'roomId': _roomId,
        'membership': 'joined',
      }),
      'pinned_messages' => jsonEncode({
        'roomId': _roomId,
        'canPin': false,
        'isLoading': false,
        'messages': <Object>[],
      }),
      'room_identity_warnings' => jsonEncode({
        'roomId': args['roomId'],
        'warnings': <Object>[],
      }),
      'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
      'room_members' => jsonEncode({
        'members': [for (final name in _memberNames) _memberJson(name)],
        'canChangePowerLevels': false,
        'maxGrantablePowerLevel': 0,
        'defaultPowerLevel': 0,
      }),
      _ => null,
    };
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

List<ChatMessage> _timelineMessages() => [
  ChatMessage(
    id: 'id0',
    eventId: r'$event0',
    senderId: '@bob:localhost',
    senderName: 'bob',
    body: 'hello',
    timestamp: DateTime(2026, 10, 30),
  ),
  ChatMessage(
    id: 'id1',
    eventId: r'$mine',
    senderId: '@me:localhost',
    senderName: 'me',
    body: 'original',
    timestamp: DateTime(2026, 10, 30, 1),
    isMe: true,
    canEdit: true,
  ),
];

final _composer = find.byType(TextField);

TextEditingController _controller(WidgetTester tester) =>
    tester.widget<TextField>(_composer).controller!;

FocusNode _focusNode(WidgetTester tester) =>
    tester.widget<TextField>(_composer).focusNode!;

Finder _suggestion(String name) => find.ancestor(
  of: find.text('@${name.toLowerCase()}:localhost'),
  matching: find.byType(InkWell),
);

Future<_FakeNative> _openRoom(WidgetTester tester) async {
  final native = _FakeNative();
  MeteorNative.instanceForTesting = native;
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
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
              FakeTimeline(messages: _timelineMessages()),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return native;
}

Future<void> _typeMention(WidgetTester tester) async {
  await tester.showKeyboard(_composer);
  await tester.enterText(_composer, 'hi @car');
  await tester.pumpAndSettle();
  expect(find.text('Carol'), findsOneWidget);
}

Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

void _expectHighlighted(WidgetTester tester, String name) {
  for (final other in _memberNames.take(5)) {
    expect(
      tester.getSemantics(_suggestion(other)),
      isSemantics(
        label: '$other\n@${other.toLowerCase()}:localhost',
        isButton: true,
        isSelected: other == name,
      ),
      reason: '$other ${other == name ? 'is' : 'is not'} highlighted',
    );
  }
}

void _expectComposerAfterMention(WidgetTester tester, String text) {
  final controller = _controller(tester);
  expect(controller.text, text);
  expect(controller.selection, TextSelection.collapsed(offset: text.length));
  expect(_focusNode(tester).hasPrimaryFocus, isTrue);
  expect(find.text('@carol:localhost'), findsNothing);
}

/// Desktop, where the keyboard highlight shows from the start.
final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  testWidgets('the arrows move the highlight from the first suggestion', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _openRoom(tester);
    await _typeMention(tester);
    _expectHighlighted(tester, 'Carol');

    await _press(tester, LogicalKeyboardKey.arrowDown);
    _expectHighlighted(tester, 'Carlos');
    await _press(tester, LogicalKeyboardKey.arrowDown);
    _expectHighlighted(tester, 'Caroline');
    await _press(tester, LogicalKeyboardKey.arrowUp);
    _expectHighlighted(tester, 'Carlos');
    expect(_controller(tester).selection.baseOffset, 'hi @car'.length);
    semantics.dispose();
  }, variant: _desktop);

  testWidgets('moving past the first suggestion wraps to the last one and '
      'scrolls it into view', (tester) async {
    final semantics = tester.ensureSemantics();
    await _openRoom(tester);
    await _typeMention(tester);
    final list = find.ancestor(
      of: _suggestion('Carol'),
      matching: find.byType(Scrollable),
    );
    expect(
      tester.getRect(_suggestion('Carla')).bottom,
      greaterThan(tester.getRect(list).bottom),
    );

    await _press(tester, LogicalKeyboardKey.arrowUp);
    _expectHighlighted(tester, 'Carla');
    expect(
      tester.getRect(_suggestion('Carla')).bottom,
      lessThanOrEqualTo(tester.getRect(list).bottom),
    );

    await _press(tester, LogicalKeyboardKey.arrowDown);
    _expectHighlighted(tester, 'Carol');
    expect(
      tester.getRect(_suggestion('Carol')).top,
      greaterThanOrEqualTo(tester.getRect(list).top),
    );
    semantics.dispose();
  }, variant: _desktop);

  testWidgets('Enter picks the highlighted suggestion instead of sending', (
    tester,
  ) async {
    final native = await _openRoom(tester);
    await _typeMention(tester);

    await _press(tester, LogicalKeyboardKey.arrowDown);
    await _press(tester, LogicalKeyboardKey.enter);

    _expectComposerAfterMention(tester, 'hi @Carlos ');
    expect(native.sends, 0);
  }, variant: _desktop);

  testWidgets('Tab picks the highlighted suggestion and keeps the focus', (
    tester,
  ) async {
    await _openRoom(tester);
    await _typeMention(tester);

    await _press(tester, LogicalKeyboardKey.tab);

    _expectComposerAfterMention(tester, 'hi @Carol ');
  }, variant: _desktop);

  testWidgets('holding Tab after it picked keeps the focus in the composer', (
    tester,
  ) async {
    await _openRoom(tester);
    await _typeMention(tester);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();

    _expectComposerAfterMention(tester, 'hi @Carol ');
  }, variant: _desktop);

  testWidgets('Esc closes the suggestions before it cancels a reply', (
    tester,
  ) async {
    await _openRoom(tester);
    await tester.longPress(find.textContaining('hello').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();
    await _typeMention(tester);

    await _press(tester, LogicalKeyboardKey.escape);
    expect(find.text('Carol'), findsNothing);
    expect(find.text('Replying to bob'), findsOneWidget);
    expect(_controller(tester).text, 'hi @car');

    await _press(tester, LogicalKeyboardKey.escape);
    expect(find.text('Replying to bob'), findsNothing);
  });

  testWidgets('Esc closes the suggestions before it cancels an edit', (
    tester,
  ) async {
    await _openRoom(tester);
    await tester.longPress(find.textContaining('original').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(_composer, 'original @car');
    await tester.pumpAndSettle();
    expect(find.text('Carol'), findsOneWidget);

    await _press(tester, LogicalKeyboardKey.escape);
    expect(find.text('Carol'), findsNothing);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);

    await _press(tester, LogicalKeyboardKey.escape);
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    expect(_controller(tester).text, isEmpty);
  });

  testWidgets('dismissed suggestions come back once the query changes', (
    tester,
  ) async {
    await _openRoom(tester);
    await _typeMention(tester);
    await _press(tester, LogicalKeyboardKey.escape);
    expect(find.text('Carol'), findsNothing);

    await tester.enterText(_composer, 'hi @caro');
    await tester.pumpAndSettle();
    expect(find.text('Carol'), findsOneWidget);
  }, variant: _desktop);

  testWidgets('tapping a suggestion puts the focus back in the composer', (
    tester,
  ) async {
    await _openRoom(tester);
    await _typeMention(tester);
    _focusNode(tester).unfocus();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Caroline'));
    await tester.pumpAndSettle();

    _expectComposerAfterMention(tester, 'hi @Caroline ');
  }, variant: _desktop);

  testWidgets('touch input shows no highlight', (tester) async {
    final semantics = tester.ensureSemantics();
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTouch;
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    await _openRoom(tester);
    await _typeMention(tester);

    _expectHighlighted(tester, '');
    semantics.dispose();
  });
}
