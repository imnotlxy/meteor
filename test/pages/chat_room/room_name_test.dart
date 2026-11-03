import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!named:localhost';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emit(String name, Object? payload) =>
      _events.add(NativeEvent(name: name, payload: payload));

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'knock_requests' => jsonEncode({
          'roomId': args['roomId'],
          'requests': <Object>[],
        }),
        'own_membership' => jsonEncode({
          'roomId': args['roomId'],
          'membership': 'joined',
        }),
        'pinned_messages' => jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'room_identity_warnings' => jsonEncode({
          'roomId': args['roomId'],
          'warnings': <Object>[],
        }),
        'user_presence' => jsonEncode({
          'userId': args['userId'],
          'presence': 'offline',
          'currentlyActive': false,
        }),
        'user_presences' => '[]',
        'typing_users' => jsonEncode({
          'roomId': args['roomId'],
          'users': <Object>[],
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

Map<String, Object?> _summary(
  String id,
  String name, {
  int joinedMembersCount = 3,
}) => {
  'id': id,
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': joinedMembersCount,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'aliases': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('the header follows a rename synced while the room is open', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Before',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Before'), findsOneWidget);

    native.emit('room_summary', _summary('!other:localhost', 'Elsewhere'));
    await tester.pumpAndSettle();
    expect(find.text('Before'), findsOneWidget);

    native.emit('room_summary', _summary(_roomId, 'After'));
    await tester.pumpAndSettle();
    expect(find.text('After'), findsOneWidget);

    native.emit('room_list', [_summary(_roomId, 'Listed')]);
    await tester.pumpAndSettle();
    expect(find.text('Listed'), findsOneWidget);
  });

  Future<void> pumpPage(WidgetTester tester, ChatRoomPage page) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: page,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a group header shows the joined member count as it changes', (
    tester,
  ) async {
    await pumpPage(
      tester,
      ChatRoomPage(
        roomId: _roomId,
        roomName: 'Group',
        joinedMembersCount: 3,
        timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
            FakeTimeline(),
      ),
    );
    expect(find.text('3 members'), findsOneWidget);

    native.emit(
      'room_summary',
      _summary(_roomId, 'Group', joinedMembersCount: 4),
    );
    await tester.pumpAndSettle();
    expect(find.text('4 members'), findsOneWidget);

    native.emit(
      'room_summary',
      _summary(_roomId, 'Group', joinedMembersCount: 1),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 member'), findsOneWidget);
  });

  testWidgets('a direct chat header shows no member count', (tester) async {
    await pumpPage(
      tester,
      ChatRoomPage(
        roomId: _roomId,
        roomName: 'Bob',
        directUserId: '@bob:localhost',
        joinedMembersCount: 2,
        timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
            FakeTimeline(),
      ),
    );
    expect(find.textContaining('member'), findsNothing);
  });
}
