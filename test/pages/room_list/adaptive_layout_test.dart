import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/pages/room_list/detail_pane_navigator.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/settings_group.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

Map<String, Object?> _room(String id, String name) => {
  'id': id,
  'name': name,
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

const _compact = 500.0;
const _medium = 700.0;
const _expanded = 1200.0;

/// Checks the room list's adaptive layout in the three Material 3 width
/// classes: how it navigates, where the new chat button sits, and that pages
/// opened beside the list open in the detail pane and stay open while the
/// window changes between one and two panes.
void main() {
  setUp(
    () => MeteorNative.instanceForTesting = FakeNative(
      rooms: [
        _room('!general:localhost', 'General'),
        _room('!design:localhost', 'Design'),
      ],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
        'list_accounts': {
          'accounts': [
            {
              'id': 'me',
              'userId': '@me:localhost',
              'homeserverUrl': 'http://localhost:8008/',
              'displayName': 'Me',
              'isActive': true,
              'needsSignIn': false,
              'unreadCount': 0,
              'unreadMentionsCount': 0,
            },
          ],
        },
      },
    ),
  );
  tearDown(() => MeteorNative.instanceForTesting = null);

  final linux = TargetPlatformVariant.only(TargetPlatform.linux);
  final notificationTarget = ValueNotifier<NotificationTarget?>(null);

  Future<void> pumpPage(WidgetTester tester, {required double width}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    notificationTarget.value = null;
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => AppShortcuts(child: child!),
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
            child: RoomListPage(
              pendingNotificationTarget: notificationTarget,
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  FakeTimeline(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> setWidth(WidgetTester tester, double width) async {
    tester.view.physicalSize = Size(width, 800);
    await tester.pumpAndSettle();
  }

  Finder roomTile(String name) =>
      find.descendant(of: find.byType(RoomTile), matching: find.text(name));
  Finder inDetailPane(Finder finder) =>
      find.descendant(of: find.byType(DetailPaneNavigator), matching: finder);
  final roomList = find.byType(RoomSearchBar);
  final newChatButton = find.byTooltip('New Chat');

  Future<void> openSettings(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
  }

  Future<void> openRoomDetails(WidgetTester tester) async {
    await tester.tap(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.byIcon(Icons.more_vert),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Room details'));
    await tester.pumpAndSettle();
  }

  Future<void> pressBack(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  }

  group('navigation', () {
    testWidgets('a compact window has a bottom bar and a floating button', (
      tester,
    ) async {
      await pumpPage(tester, width: _compact);

      expect(find.byType(NavigationBar), findsOneWidget);
      expect(find.byType(NavigationRail), findsNothing);
      expect(
        find.descendant(
          of: find.byType(NavigationBar),
          matching: find.text('Chats'),
        ),
        findsOneWidget,
      );
      final fab = tester.widget<FloatingActionButton>(
        find.byType(FloatingActionButton),
      );
      expect(fab.isExtended, isTrue);
      expect(find.byType(DetailPaneNavigator), findsNothing);
    }, variant: linux);

    for (final (name, width) in [
      ('medium', _medium),
      ('expanded', _expanded),
    ]) {
      testWidgets('a $name window has a rail with the button atop it', (
        tester,
      ) async {
        await pumpPage(tester, width: width);

        expect(find.byType(NavigationBar), findsNothing);
        final rail = find.byType(NavigationRail);
        expect(rail, findsOneWidget);
        expect(
          find.descendant(of: rail, matching: newChatButton),
          findsOneWidget,
        );
        expect(find.byType(FloatingActionButton), findsOneWidget);
        final buttonRect = tester.getRect(newChatButton);
        final chatsRect = tester.getRect(
          find.descendant(of: rail, matching: find.text('Chats')),
        );
        expect(buttonRect.bottom, lessThanOrEqualTo(chatsRect.top));
        expect(
          buttonRect.right,
          lessThanOrEqualTo(tester.getRect(roomList).left),
        );

        await tester.tap(newChatButton);
        await tester.pumpAndSettle();
        expect(find.text('Discover'), findsOneWidget);
      }, variant: linux);
    }

    testWidgets('the rail keeps its place for the spaces', (tester) async {
      await pumpPage(tester, width: _medium);
      final rail = find.byType(NavigationRail);
      final chatsTop = tester
          .getRect(find.descendant(of: rail, matching: find.text('Chats')))
          .top;

      await tester.tap(
        find.descendant(of: rail, matching: find.text('Spaces')),
      );
      await tester.pumpAndSettle();

      expect(
        tester
            .getRect(find.descendant(of: rail, matching: find.text('Chats')))
            .top,
        chatsTop,
      );
      expect(newChatButton.hitTestable(), findsNothing);
    }, variant: linux);

    testWidgets('a medium window still opens a room over the list', (
      tester,
    ) async {
      await pumpPage(tester, width: _medium);

      await tester.tap(roomTile('General'));
      await tester.pumpAndSettle();
      expect(find.byType(ChatRoomPage), findsOneWidget);
      expect(roomList.hitTestable(), findsNothing);

      await pressBack(tester);
      expect(find.byType(ChatRoomPage), findsNothing);
      expect(roomList.hitTestable(), findsOneWidget);
    }, variant: linux);
  });

  group('compact window as before', () {
    testWidgets('settings and room details cover the whole window', (
      tester,
    ) async {
      await pumpPage(tester, width: _compact);

      await openSettings(tester);
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(roomList.hitTestable(), findsNothing);
      await pressBack(tester);
      expect(find.byType(SettingsPage), findsNothing);

      await tester.tap(roomTile('General'));
      await tester.pumpAndSettle();
      await openRoomDetails(tester);
      expect(find.byType(RoomDetailsPage), findsOneWidget);
      expect(inDetailPane(find.byType(RoomDetailsPage)), findsNothing);

      await pressBack(tester);
      expect(find.byType(RoomDetailsPage), findsNothing);
      expect(find.byType(ChatRoomPage), findsOneWidget);
      await pressBack(tester);
      expect(find.byType(ChatRoomPage), findsNothing);
      expect(roomList.hitTestable(), findsOneWidget);
    }, variant: linux);
  });

  group('detail pane', () {
    testWidgets('settings open beside the list and close with back', (
      tester,
    ) async {
      await pumpPage(tester, width: _expanded);

      await openSettings(tester);
      expect(inDetailPane(find.byType(SettingsPage)), findsOneWidget);
      expect(roomList.hitTestable(), findsOneWidget);
      expect(roomTile('General').hitTestable(), findsOneWidget);

      await pressBack(tester);
      expect(find.byType(SettingsPage), findsNothing);
      expect(find.text('Select a room'), findsOneWidget);
    }, variant: linux);

    testWidgets('room details open beside the list and close with escape', (
      tester,
    ) async {
      await pumpPage(tester, width: _expanded);
      await tester.tap(roomTile('General'));
      await tester.pumpAndSettle();

      await openRoomDetails(tester);
      expect(inDetailPane(find.byType(RoomDetailsPage)), findsOneWidget);
      expect(roomTile('Design').hitTestable(), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(RoomDetailsPage), findsNothing);
      expect(inDetailPane(find.byType(ChatRoomPage)), findsOneWidget);
    }, variant: linux);

    testWidgets('picking a room from the list closes the pages over it', (
      tester,
    ) async {
      await pumpPage(tester, width: _expanded);
      await tester.tap(roomTile('General'));
      await tester.pumpAndSettle();
      await openRoomDetails(tester);
      await openSettings(tester);

      await tester.tap(roomTile('Design'));
      await tester.pumpAndSettle();

      expect(find.byType(SettingsPage), findsNothing);
      expect(find.byType(RoomDetailsPage), findsNothing);
      final room = tester.widget<ChatRoomPage>(find.byType(ChatRoomPage));
      expect(room.roomId, '!design:localhost');
    }, variant: linux);
  });

  group('detail pane from elsewhere', () {
    testWidgets('account settings from the account menu open beside the list', (
      tester,
    ) async {
      await pumpPage(tester, width: _expanded);

      await tester.tap(find.byTooltip('Switch account'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Account settings'));
      await tester.pumpAndSettle();

      expect(inDetailPane(find.byType(SettingsPage)), findsOneWidget);
      expect(roomTile('General').hitTestable(), findsOneWidget);
    }, variant: linux);

    testWidgets('a notification of the open room closes the pages over it', (
      tester,
    ) async {
      await pumpPage(tester, width: _expanded);
      await tester.tap(roomTile('General'));
      await tester.pumpAndSettle();
      await openRoomDetails(tester);
      await openSettings(tester);

      notificationTarget.value = const NotificationTarget(
        roomId: '!general:localhost',
        eventId: r'$new',
      );
      await tester.pumpAndSettle();

      expect(find.byType(SettingsPage), findsNothing);
      expect(find.byType(RoomDetailsPage), findsNothing);
      expect(inDetailPane(find.byType(ChatRoomPage)), findsOneWidget);
    }, variant: linux);

    testWidgets('a notification of the open room keeps its chat in one pane', (
      tester,
    ) async {
      await pumpPage(tester, width: _expanded);
      await tester.tap(roomTile('General'));
      await tester.pumpAndSettle();
      await openRoomDetails(tester);
      await setWidth(tester, _compact);

      notificationTarget.value = const NotificationTarget(
        roomId: '!general:localhost',
        eventId: r'$new',
      );
      await tester.pumpAndSettle();

      expect(find.byType(RoomDetailsPage), findsNothing);
      expect(find.byType(ChatRoomPage), findsOneWidget);
      expect(inDetailPane(find.byType(ChatRoomPage)), findsOneWidget);

      await pressBack(tester);
      expect(find.byType(ChatRoomPage), findsNothing);
      expect(roomList.hitTestable(), findsOneWidget);
    }, variant: linux);
  });

  testWidgets('room details stay readable in a wide pane', (tester) async {
    await pumpPage(tester, width: 2400);
    await tester.tap(roomTile('General'));
    await tester.pumpAndSettle();
    await openRoomDetails(tester);

    final pane = tester.getRect(find.byType(DetailPaneNavigator));
    final groups = find.descendant(
      of: find.byType(RoomDetailsPage),
      matching: find.byType(SettingsGroup),
    );
    expect(groups, findsWidgets);
    final group = tester.getRect(groups.first);
    expect(group.width, kMaxContentWidth);
    expect(group.center.dx, closeTo(pane.center.dx, 1));
  }, variant: linux);

  group('resizing', () {
    testWidgets('pages in the pane survive one pane and come back beside '
        'the list', (tester) async {
      await pumpPage(tester, width: _expanded);
      await tester.tap(roomTile('General'));
      await tester.pumpAndSettle();
      await openRoomDetails(tester);

      await setWidth(tester, _compact);
      expect(find.byType(RoomDetailsPage), findsOneWidget);
      expect(roomList, findsNothing);

      await setWidth(tester, _expanded);
      expect(inDetailPane(find.byType(RoomDetailsPage)), findsOneWidget);
      expect(roomList.hitTestable(), findsOneWidget);

      await setWidth(tester, _medium);
      await pressBack(tester);
      expect(find.byType(RoomDetailsPage), findsNothing);
      expect(find.byType(ChatRoomPage), findsOneWidget);

      await pressBack(tester);
      expect(find.byType(ChatRoomPage), findsNothing);
      expect(roomList.hitTestable(), findsOneWidget);
      expect(find.byType(NavigationRail), findsOneWidget);
    }, variant: linux);

    testWidgets('settings without a room go back to the list in one pane', (
      tester,
    ) async {
      await pumpPage(tester, width: _expanded);
      await openSettings(tester);

      await setWidth(tester, _compact);
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.text('Select a room'), findsNothing);

      await pressBack(tester);
      expect(find.byType(SettingsPage), findsNothing);
      expect(roomList.hitTestable(), findsOneWidget);
      expect(find.byType(NavigationBar), findsOneWidget);

      await setWidth(tester, _expanded);
      expect(find.text('Select a room'), findsOneWidget);
    }, variant: linux);
  });
}
