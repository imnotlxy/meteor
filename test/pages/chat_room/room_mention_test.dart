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
import '../../support/message_documents.dart';

const _roomId = '!everyone:localhost';

Map<String, Object?> _members({required bool canNotifyRoom}) => {
  'members': [
    {
      'userId': '@carol:localhost',
      'displayName': 'Carol',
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
    },
  ],
  'canChangePowerLevels': false,
  'maxGrantablePowerLevel': 0,
  'defaultPowerLevel': 0,
  'canNotifyRoom': canNotifyRoom,
};

final _composer = find.byType(TextField);
final _roomEntry = find.text('Notify everyone in this room');

TextEditingController _controller(WidgetTester tester) =>
    tester.widget<TextField>(_composer).controller!;

Future<FakeNative> _openRoom(
  WidgetTester tester, {
  required bool canNotifyRoom,
  List<ChatMessage> messages = const [],
}) async {
  final native = FakeNative(
    responses: {
      ...chatRoomResponses,
      'room_members': _members(canNotifyRoom: canNotifyRoom),
    },
  );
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
              FakeTimeline(messages: messages),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return native;
}

Future<void> _type(WidgetTester tester, String text) async {
  await tester.showKeyboard(_composer);
  await tester.enterText(_composer, text);
  await tester.pumpAndSettle();
}

Future<void> _send(WidgetTester tester) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await tester.pumpAndSettle();
}

/// Desktop, where Enter sends.
final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  readHtmlWithoutDocuments();
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  testWidgets('@room leads the suggestions of whoever may notify the room', (
    tester,
  ) async {
    await _openRoom(tester, canNotifyRoom: true);
    await _type(tester, 'hi @');

    expect(_roomEntry, findsOneWidget);
    expect(find.text('Carol'), findsOneWidget);
    expect(
      tester.getTopLeft(_roomEntry).dy,
      lessThan(tester.getTopLeft(find.text('Carol')).dy),
    );

    await _type(tester, 'hi @ro');
    expect(_roomEntry, findsOneWidget);
    await _type(tester, 'hi @car');
    expect(_roomEntry, findsNothing);
    expect(find.text('Carol'), findsOneWidget);
  });

  testWidgets('without the power to notify the room there is no @room', (
    tester,
  ) async {
    await _openRoom(tester, canNotifyRoom: false);
    await _type(tester, 'hi @');

    expect(find.text('Carol'), findsOneWidget);
    expect(_roomEntry, findsNothing);
  });

  testWidgets('@room follows a change of the power levels from sync', (
    tester,
  ) async {
    final native = await _openRoom(tester, canNotifyRoom: false);
    await _type(tester, 'hi @');
    expect(_roomEntry, findsNothing);

    native.responses['room_members'] = _members(canNotifyRoom: true);
    native.emit('room_details_changed', '!elsewhere:localhost');
    await tester.pumpAndSettle();
    expect(_roomEntry, findsNothing);

    native.emit('room_details_changed', _roomId);
    await tester.pumpAndSettle();
    expect(_roomEntry, findsOneWidget);

    native.responses['room_members'] = _members(canNotifyRoom: false);
    native.emit('room_details_changed', _roomId);
    await tester.pumpAndSettle();
    expect(_roomEntry, findsNothing);
  });

  testWidgets('a picked @room goes out as m.mentions.room with @room in both '
      'bodies', (tester) async {
    final native = await _openRoom(tester, canNotifyRoom: true);
    await _type(tester, 'lunch @');
    await tester.tap(_roomEntry);
    await tester.pumpAndSettle();
    expect(_controller(tester).text, 'lunch @room ');

    await _type(tester, 'lunch @room now');
    await _send(tester);

    final sent = native.argsOf('send_message').single;
    expect(sent['mentionsRoom'], isTrue);
    expect(sent['mentions'], isEmpty);
    expect(sent['body'], 'lunch @room now');
    expect(sent['formattedBody'], 'lunch @room now');
  }, variant: _desktop);

  testWidgets('a typed @room that was never picked notifies nobody', (
    tester,
  ) async {
    final native = await _openRoom(tester, canNotifyRoom: true);
    await _type(tester, 'about @room');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _type(tester, 'about @room service');
    await _send(tester);

    final sent = native.argsOf('send_message').single;
    expect(sent['mentionsRoom'], isFalse);
  }, variant: _desktop);

  testWidgets('editing a message that mentions the room keeps the mention', (
    tester,
  ) async {
    final native = await _openRoom(
      tester,
      canNotifyRoom: true,
      messages: [
        ChatMessage(
          id: 'id0',
          eventId: r'$mine',
          senderId: '@me:localhost',
          senderName: 'me',
          body: '@room lunch',
          formattedBody: '@room lunch',
          timestamp: DateTime(2026, 11, 8),
          isMe: true,
          canEdit: true,
        ),
      ],
    );
    await tester.longPress(find.textContaining('lunch').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await _type(tester, '@room lunch at noon');
    await _send(tester);

    final edit = native.argsOf('edit_message').single;
    expect(edit['mentionsRoom'], isTrue);
    expect(edit['body'], '@room lunch at noon');
  }, variant: _desktop);
}
