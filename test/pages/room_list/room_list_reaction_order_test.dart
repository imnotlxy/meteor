import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

Map<String, Object?> _message(String eventId, int timestamp) => {
  'eventId': eventId,
  'preview': {'type': 'text', 'body': 'see you at 8'},
  'timestampMillis': timestamp,
  'senderId': '@me:localhost',
  'senderName': 'Me',
  'isOwnMessage': true,
  'isSystem': false,
  'isMention': false,
  'isReplacement': false,
};

Map<String, Object?> _reaction(int timestamp, Map<String, Object?> covered) => {
  'eventId': r'$reaction',
  'preview': {'type': 'reaction', 'key': '👍', 'message': covered['preview']},
  'timestampMillis': timestamp,
  'senderId': '@bob:localhost',
  'senderName': 'Bob',
  'isOwnMessage': false,
  'isSystem': false,
  'isMention': false,
  'isReplacement': false,
  'covered': covered,
};

Map<String, Object?> _room(String name, Map<String, Object?> lastMessage) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'lastMessage': lastMessage,
  'unreadCount': 0,
  'canSendMessages': true,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

/// Checks that a reaction shown as a room's preview leaves the room where its
/// latest message puts it.
void main() {
  late FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    native = FakeNative(
      rooms: [
        _room('Earlier', _message(r'$earlier', 1000)),
        _room('Later', _message(r'$later', 2000)),
      ],
      responses: {'space_list': <Object>[]},
    );
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = const Size(500, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    // The tiles' day-rollover timer is a process-wide singleton; creating it
    // on the real clock keeps it out of the fake clock's pending timers.
    await tester.runAsync(
      () => tester.pumpWidget(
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
              child: const RoomListPage(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  List<String> listed(WidgetTester tester) => [
    for (final tile in tester.widgetList<RoomTile>(find.byType(RoomTile)))
      tile.room.name,
  ];

  testWidgets('a reaction newer than every message does not move its room', (
    tester,
  ) async {
    await pumpPage(tester);
    expect(listed(tester), ['Later', 'Earlier']);

    native.emitRoom(
      _room('Earlier', _reaction(3000, _message(r'$earlier', 1000))),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Bob reacted with 👍 to your message "see you at 8"',
        findRichText: true,
      ),
      findsOne,
    );
    expect(listed(tester), ['Later', 'Earlier']);

    native.emitRoom(_room('Earlier', _message(r'$newest', 4000)));
    await tester.pumpAndSettle();
    expect(listed(tester), ['Earlier', 'Later']);
  });
}
