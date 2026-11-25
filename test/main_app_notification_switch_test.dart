import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/main.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/theme/app_fonts.dart';

import 'support/fake_native.dart';
import 'support/test_settings.dart';
import 'support/fake_notification_service.dart';

Map<String, Object?> _room(String id, String name) => {
  'id': id,
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 2,
  'joinedMembersCount': 2,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

/// A notification of another account opens its room in that account, also
/// when the switch to it ends and the next session starts with no frame in
/// between, which leaves the room list of the account switched away from
/// in the tree until the next frame.
void main() {
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('a notification of another account opens its room there', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1400, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const roomId = '!call:localhost';
    final native = FakeNative(
      rooms: [_room(roomId, 'Call')],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
    var running = 'first';
    final taps = NotificationTapRouter(
      runningAccountId: () async => running,
      switchToAccount: (accountId) async {
        running = accountId;
        native
          ..emit('account_switching', {'signedOut': false})
          ..emit('session_restored', true);
      },
    );

    await tester.pumpWidget(
      MainApp(
        dataDir: '/unused',
        settings: createTestSettings(),
        initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
        notificationService: FakeNotificationService(),
        notificationTaps: taps,
      ),
    );
    native.emit('session_restored', true);
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsNothing);

    taps.open(const NotificationTarget(accountId: 'second', roomId: roomId));
    await tester.pumpAndSettle();

    expect(running, 'second');
    expect(
      find.byWidgetPredicate(
        (widget) => widget is ChatRoomPage && widget.roomId == roomId,
      ),
      findsOneWidget,
    );
  });
  group('a tap while the account switcher changes accounts', () {
    const roomId = '!next:localhost';
    late FakeNative native;
    late String running;
    late NotificationTapRouter taps;

    Future<void> launch(WidgetTester tester) async {
      tester.view
        ..physicalSize = const Size(1400, 900)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      native = FakeNative(
        rooms: [_room(roomId, 'Next')],
        responses: {
          ...chatRoomResponses,
          'space_list': <Object>[],
          'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
          'account_management': {'isExternal': false},
          'user_presences': <Object>[],
        },
        failUnanswered: true,
      );
      MeteorNative.instanceForTesting = native;
      running = 'first';
      taps = NotificationTapRouter(runningAccountId: () async => running);
      await tester.pumpWidget(
        MainApp(
          dataDir: '/unused',
          settings: createTestSettings(),
          initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
          notificationService: FakeNotificationService(),
          notificationTaps: taps,
        ),
      );
      native.emit('session_restored', true);
      await tester.pumpAndSettle();
    }

    Finder openRoom() => find.byWidgetPredicate(
      (widget) => widget is ChatRoomPage && widget.roomId == roomId,
    );

    testWidgets('opens in the next account once it runs', (tester) async {
      await launch(tester);

      native.emit('account_switching', {'signedOut': false});
      await tester.pump();
      taps.open(const NotificationTarget(accountId: 'second', roomId: roomId));
      running = 'second';
      native.emit('session_restored', true);
      await tester.pumpAndSettle();

      expect(openRoom(), findsOneWidget);
    });

    testWidgets('is dropped when no account could be restored', (tester) async {
      await launch(tester);

      native.emit('account_switching', {'signedOut': false});
      await tester.pump();
      taps.open(const NotificationTarget(accountId: 'second', roomId: roomId));
      native.emit('session_restored', false);
      await tester.pumpAndSettle();
      running = 'second';
      native.emit('login_completed', {'success': true});
      await tester.pumpAndSettle();

      expect(openRoom(), findsNothing);
    });
  });
}
