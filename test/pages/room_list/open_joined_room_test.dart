import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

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
  'activeMembersCount': 1,
  'joinedMembersCount': 1,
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

const _created = '!lounge:localhost';
final _general = _room('!general:localhost', 'General');
final _lounge = _room(_created, 'Lounge');

/// A room the user just created opens once the room list has it, even when
/// the list hears of it only after the command that created it answered.
void main() {
  late FakeNative native;
  final linux = TargetPlatformVariant.only(TargetPlatform.linux);

  setUp(() {
    native = FakeNative(
      rooms: [_general],
      responses: {
        ...chatRoomResponses,
        'create_room': {'roomId': _created, 'addedToSpace': false},
        'space_list': <Object>[],
        'user_presences': <Object>[],
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 1400);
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
              pendingNotificationTarget: ValueNotifier<NotificationTarget?>(
                null,
              ),
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  FakeTimeline(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> createLounge(WidgetTester tester) async {
    await tester.tap(find.byTooltip('New Chat (Ctrl+N)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New Room'));
    await tester.pumpAndSettle();
    final newRoomPage = find.byType(NewRoomPage);
    await tester.enterText(
      find.descendant(of: newRoomPage, matching: find.byType(TextField)).first,
      'Lounge',
    );
    final create = find.descendant(
      of: newRoomPage,
      matching: find.text('Create Room'),
    );
    await tester.tap(create);
    await tester.pumpAndSettle();
  }

  Iterable<String> openRooms(WidgetTester tester) => tester
      .widgetList<ChatRoomPage>(find.byType(ChatRoomPage))
      .map((page) => page.roomId);

  testWidgets('a room the list already has opens right away', (tester) async {
    await pumpPage(tester);
    native.setRooms([_general, _lounge]);

    await createLounge(tester);

    expect(openRooms(tester), [_created]);
  }, variant: linux);

  testWidgets('a room the list hears of after creating it opens then', (
    tester,
  ) async {
    await pumpPage(tester);

    await createLounge(tester);
    expect(openRooms(tester), isEmpty);

    native.emitRooms([_general, _lounge]);
    await tester.pumpAndSettle();

    expect(openRooms(tester), [_created]);
  }, variant: linux);

  testWidgets('a room picked meanwhile keeps the focus', (tester) async {
    await pumpPage(tester);

    await createLounge(tester);
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    native.emitRooms([_general, _lounge]);
    await tester.pumpAndSettle();

    expect(openRooms(tester), ['!general:localhost']);
  }, variant: linux);
}
