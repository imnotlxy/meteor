import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

Map<String, Object?> _room(String name) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'aliases': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  var rooms = [_room('General'), _room('Design')];
  final memberships = <String, String>{};

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emit(String name, Object? payload) =>
      _events.add(NativeEvent(name: name, payload: payload));

  /// What the hub sends once it finds the user no longer in [name]: the own
  /// membership first, then the room list without the room.
  void leaveElsewhere(String name, {String membership = 'left'}) {
    final roomId = '!${name.toLowerCase()}:localhost';
    memberships[roomId] = membership;
    emit('own_membership_changed', {
      'roomId': roomId,
      'membership': membership,
    });
    rooms = rooms.where((room) => room['id'] != roomId).toList();
    emit('room_list', rooms);
  }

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
        'room_list' => jsonEncode(rooms),
        'space_list' => '[]',
        'knock_requests' => jsonEncode({
          'roomId': args['roomId'],
          'requests': <Object>[],
        }),
        'own_membership' => jsonEncode({
          'roomId': args['roomId'],
          'membership': memberships[args['roomId']] ?? 'joined',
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

/// A room the user left from another session, while it is open here.
void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester, {required double width}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
            child: RoomListPage(
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  FakeTimeline(focusedEventId: focusedEventId),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final banner = find.byKey(const ValueKey('room-left-banner'));
  final chatPage = find.byType(ChatRoomPage);
  final composer = find.descendant(
    of: chatPage,
    matching: find.byType(TextField),
  );

  testWidgets('two panes keep the open room and say it was left', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    expect(composer.hitTestable(), findsOneWidget);

    native.leaveElsewhere('General');
    await tester.pumpAndSettle();

    expect(chatPage, findsOneWidget);
    expect(banner, findsOneWidget);
    expect(find.text("You're no longer in this room"), findsOneWidget);
    expect(composer.hitTestable(), findsNothing);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.text('Design'));
    await tester.pumpAndSettle();

    expect(banner, findsNothing);
    expect(find.text('General'), findsNothing);
    expect(composer.hitTestable(), findsOneWidget);
  });

  testWidgets('another room left elsewhere leaves the open room alone', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();

    native.leaveElsewhere('Design');
    await tester.pumpAndSettle();

    expect(find.text('Design'), findsNothing);
    expect(banner, findsNothing);
    expect(composer.hitTestable(), findsOneWidget);
  });

  testWidgets('a single pane keeps the room page open until it is closed', (
    tester,
  ) async {
    await pumpPage(tester, width: 500);
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();

    native.leaveElsewhere('General', membership: 'banned');
    await tester.pumpAndSettle();

    expect(banner, findsOneWidget);
    expect(find.text('You were banned from this room'), findsOneWidget);
    expect(composer.hitTestable(), findsNothing);

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    expect(chatPage, findsNothing);
    expect(find.text('General'), findsNothing);
    expect(find.text('Design'), findsOneWidget);
  });

  testWidgets('the banner stays when the layout switches to one pane', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    native.leaveElsewhere('General');
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(500, 800);
    await tester.pumpAndSettle();

    expect(chatPage, findsOneWidget);
    expect(banner, findsOneWidget);
    expect(composer.hitTestable(), findsNothing);
  });
}
