import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

import 'package:meteor/shortcuts/app_shortcuts.dart';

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

final _rooms = [
  _room('!general:localhost', 'General'),
  _room('!design:localhost', 'Design'),
];

/// Runs the real room list, with its chat rooms, against a fake native layer
/// to check where keyboard focus is as the list starts and as rooms open and
/// close, and the order in which Tab walks the panes.
void main() {
  late FakeNative native;

  setUp(
    () => MeteorNative.instanceForTesting = native = FakeNative(
      rooms: _rooms,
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
  final android = TargetPlatformVariant.only(TargetPlatform.android);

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
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => AppShortcuts(child: child!),
          home: NotificationCoordinatorScope(
            coordinator: NotificationCoordinator(
              settings: settings,
              taps: NotificationTapRouter(),
            ),
            child: RoomListPage(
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

  Future<void> pressTab(WidgetTester tester, {bool backwards = false}) async {
    if (backwards) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    if (backwards) {
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    }
    await tester.pumpAndSettle();
  }

  T? focusedWithin<T extends Widget>() => FocusManager
      .instance
      .primaryFocus
      ?.context
      ?.findAncestorWidgetOfExactType<T>();

  /// The room whose composer has keyboard focus, if any.
  String? focusedComposerRoomId() {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context?.findAncestorStateOfType<EditableTextState>() == null) {
      return null;
    }
    return context!.findAncestorWidgetOfExactType<ChatRoomPage>()?.roomId;
  }

  /// The part of the window that has keyboard focus.
  String focusedPane() {
    if (focusedWithin<NavigationRail>() != null) {
      return 'rail';
    }
    if (focusedWithin<ChatRoomPage>() != null) {
      return 'detail';
    }
    if (focusedWithin<RoomSearchBar>() != null) {
      return 'search';
    }
    if (focusedWithin<RoomListFilterBar>() != null) {
      return 'filters';
    }
    if (focusedWithin<RoomTile>() != null) {
      return 'rooms';
    }
    final focused = FocusManager.instance.primaryFocus!;
    return focused is FocusScopeNode ? 'nothing' : 'header';
  }

  /// The panes focus passes on its way once around the window, starting
  /// from and coming back to the detail pane.
  Future<List<String>> panesAround(
    WidgetTester tester, {
    required bool backwards,
  }) async {
    final panes = [focusedPane()];
    var focusedBefore = <FocusNode>{};
    while (panes.length == 1 || panes.last != 'detail') {
      await pressTab(tester, backwards: backwards);
      final focused = FocusManager.instance.primaryFocus!;
      if (focusedPane() != panes.last) {
        panes.add(focusedPane());
        focusedBefore = {};
      }
      expect(
        focusedBefore.add(focused),
        isTrue,
        reason: 'Tab came back to $focused without leaving ${panes.last}',
      );
    }
    return panes;
  }

  testWidgets('Tab reaches the first control when the list has just started', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    expect(find.text('Select a room'), findsOneWidget);

    await pressTab(tester);
    expect(focusedPane(), 'rail');
    final first = FocusManager.instance.primaryFocus;

    await pressTab(tester);
    expect(FocusManager.instance.primaryFocus, isNot(first));
    expect(focusedPane(), 'rail');
  }, variant: linux);

  testWidgets('Shift+Tab goes around the empty detail pane to the last room', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);

    await pressTab(tester, backwards: true);
    expect(focusedWithin<RoomTile>()?.room.id, '!design:localhost');

    await pressTab(tester);
    expect(focusedPane(), 'rail');
  }, variant: linux);

  testWidgets('Tab walks the panes in the order they are laid out', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(find.text('Design'));
    await tester.pumpAndSettle();
    expect(focusedPane(), 'detail');

    expect(await panesAround(tester, backwards: false), [
      'detail',
      'rail',
      'header',
      'search',
      'filters',
      'rooms',
      'detail',
    ]);
    expect(await panesAround(tester, backwards: true), [
      'detail',
      'rooms',
      'filters',
      'search',
      'header',
      'rail',
      'detail',
    ]);
  }, variant: linux);

  testWidgets('a room opened beside the list takes focus in its composer', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);

    await tester.tap(find.text('Design'));
    await tester.pumpAndSettle();
    expect(focusedComposerRoomId(), '!design:localhost');

    await pressTab(tester, backwards: true);
    while (focusedPane() != 'rooms') {
      await pressTab(tester, backwards: true);
    }
    await pressTab(tester, backwards: true);
    expect(focusedWithin<RoomTile>()?.room.id, '!general:localhost');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(focusedComposerRoomId(), '!general:localhost');
  }, variant: linux);

  testWidgets('a room opened beside the list leaves a touch keyboard down', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);

    await tester.tap(find.text('Design'));
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsOneWidget);
    expect(focusedComposerRoomId(), isNull);
  }, variant: android);

  testWidgets('closing a room gives focus to its tile in the list', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(find.text('Design'));
    await tester.pumpAndSettle();
    await setWidth(tester, 500);
    expect(focusedComposerRoomId(), '!design:localhost');

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsNothing);
    expect(focusedWithin<RoomTile>()?.room.id, '!design:localhost');
  }, variant: linux);

  testWidgets('Tab goes on in the list once the focused room is gone', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(find.text('Design'));
    await tester.pumpAndSettle();
    expect(focusedComposerRoomId(), '!design:localhost');

    native.emitRooms([_rooms.first]);
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsNothing);

    await pressTab(tester);
    expect(focusedPane(), isNot('nothing'));
    final first = FocusManager.instance.primaryFocus;
    await pressTab(tester);
    expect(FocusManager.instance.primaryFocus, isNot(first));
    expect(focusedPane(), isNot('nothing'));
  }, variant: linux);

  testWidgets(
    'Tab starts in a page opened in the empty detail pane, and goes on '
    'once it is closed',
    (tester) async {
      await pumpPage(tester, width: 1200);

      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await pressTab(tester);
      expect(focusedWithin<SettingsPage>(), isNotNull);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsNothing);
      await pressTab(tester);
      expect(focusedPane(), isNot('nothing'));
    },
    variant: linux,
  );

  testWidgets('a page in the empty detail pane keeps taking focus as the '
      'layout changes', (tester) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();

    for (final width in [500.0, 1200.0]) {
      await setWidth(tester, width);
      expect(find.byType(SettingsPage), findsOneWidget);
      await pressTab(tester);
      expect(focusedWithin<SettingsPage>(), isNotNull, reason: 'at $width');
    }
  }, variant: linux);

  testWidgets('a room opened over the list leaves focus where it was', (
    tester,
  ) async {
    await pumpPage(tester, width: 500);

    await tester.tap(find.text('Design'));
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsOneWidget);
    expect(focusedComposerRoomId(), isNull);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsNothing);
    await pressTab(tester);
    expect(focusedPane(), isNot('nothing'));
  }, variant: linux);
}
