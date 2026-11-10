import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/widgets/fab_clearance.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

const _roomCount = 30;

Map<String, Object?> _room(int index) => {
  'id': '!room$index:localhost',
  'name': 'Room $index',
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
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

/// Checks that the "new chat" button never covers the last room once the
/// room list is scrolled to its end.
void main() {
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(
    WidgetTester tester, {
    required Size size,
    double bottomInset = 0,
  }) async {
    MeteorNative.instanceForTesting = FakeNative(
      rooms: [for (var i = 0; i < _roomCount; i++) _room(i)],
      responses: {'space_list': <Object>[]},
    );
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.view.padding = FakeViewPadding(bottom: bottomInset);
    tester.view.viewPadding = FakeViewPadding(bottom: bottomInset);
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
            child: const RoomListPage(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<Rect> scrollToLastRoom(WidgetTester tester) async {
    final roomList = find
        .ancestor(
          of: find.byType(RoomTile).first,
          matching: find.byType(CustomScrollView),
        )
        .first;
    for (var i = 0; i < 10; i++) {
      await tester.drag(roomList, const Offset(0, -2000));
      await tester.pumpAndSettle();
    }
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: roomList, matching: find.byType(Scrollable)),
    );
    final position = scrollable.position;
    expect(position.pixels, position.maxScrollExtent);

    final roomTiles = find.byType(RoomTile);
    return [
      for (var i = 0; i < roomTiles.evaluate().length; i++)
        tester.getRect(roomTiles.at(i)),
    ].reduce((a, b) => a.bottom > b.bottom ? a : b);
  }

  Future<void> expectLastRoomClearOfFab(WidgetTester tester) async {
    final lastTileRect = await scrollToLastRoom(tester);
    final fab = find.byType(FloatingActionButton);
    final fabRect = tester.getRect(fab);
    expect(fabRect.height, extendedFabHeight);
    expect(lastTileRect.overlaps(fabRect), isFalse);
    expect(lastTileRect.bottom, lessThanOrEqualTo(fabRect.top));
  }

  testWidgets('narrow layout keeps the last room above the button', (
    tester,
  ) async {
    await pumpPage(tester, size: const Size(500, 800));
    await expectLastRoomClearOfFab(tester);
  });

  testWidgets('wide layout has the button in the rail, off the rooms', (
    tester,
  ) async {
    await pumpPage(tester, size: const Size(1200, 800), bottomInset: 40);
    final fab = find.byType(FloatingActionButton);
    expect(
      find.descendant(of: find.byType(NavigationRail), matching: fab),
      findsOneWidget,
    );
    final lastTileRect = await scrollToLastRoom(tester);
    expect(lastTileRect.overlaps(tester.getRect(fab)), isFalse);
    expect(lastTileRect.bottom, lessThanOrEqualTo(800 - 40));
  });
}
