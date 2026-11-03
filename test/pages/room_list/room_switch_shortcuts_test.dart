import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';

import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

Map<String, Object?> _room(String id, String name, {int unreadCount = 0}) => {
  'id': id,
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': unreadCount,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'aliases': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

/// Without last messages the rooms keep this order in the list.
final _rooms = [
  _room('!general:localhost', 'General'),
  _room('!design:localhost', 'Design', unreadCount: 2),
  _room('!random:localhost', 'Random'),
  _room('!ops:localhost', 'Ops', unreadCount: 1),
];

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final commands = <String>[];

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    commands.add(name);
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'room_list' => jsonEncode(_rooms),
        'space_list' => '[]',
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

/// Runs the real room list, with its chat rooms, against a fake native layer
/// to check the shortcuts that step through its rooms.
void main() {
  setUp(() => MeteorNative.instanceForTesting = _FakeNative());
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester, {double width = 1200}) async {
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

  Future<void> switchRoom(
    WidgetTester tester, {
    required bool down,
    bool unread = false,
  }) async {
    final isApple = defaultTargetPlatform == TargetPlatform.macOS;
    final modifiers = [
      LogicalKeyboardKey.altLeft,
      if (isApple) LogicalKeyboardKey.metaLeft,
      if (unread) LogicalKeyboardKey.shiftLeft,
    ];
    for (final modifier in modifiers) {
      await tester.sendKeyDownEvent(modifier);
    }
    await tester.sendKeyEvent(
      down ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.arrowUp,
    );
    for (final modifier in modifiers.reversed) {
      await tester.sendKeyUpEvent(modifier);
    }
    await tester.pumpAndSettle();
  }

  String? openRoomId(WidgetTester tester) {
    final pages = find.byType(ChatRoomPage).evaluate();
    if (pages.isEmpty) {
      return null;
    }
    return (pages.single.widget as ChatRoomPage).roomId;
  }

  String? focusedComposerRoomId() {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context?.findAncestorStateOfType<EditableTextState>() == null) {
      return null;
    }
    return context!.findAncestorWidgetOfExactType<ChatRoomPage>()?.roomId;
  }

  final desktop = TargetPlatformVariant.desktop();
  final linux = TargetPlatformVariant.only(TargetPlatform.linux);

  testWidgets('steps through the rooms in list order from the composer', (
    tester,
  ) async {
    await pumpPage(tester);

    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!general:localhost');
    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!design:localhost');
    expect(focusedComposerRoomId(), '!design:localhost');
    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!random:localhost');
    await switchRoom(tester, down: false);
    expect(openRoomId(tester), '!design:localhost');
  }, variant: desktop);

  testWidgets('stops at the ends of the list', (tester) async {
    await pumpPage(tester);
    await switchRoom(tester, down: false);
    expect(openRoomId(tester), '!ops:localhost');

    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!ops:localhost');
  }, variant: linux);

  testWidgets('jumps to the next room with unread messages, wrapping around', (
    tester,
  ) async {
    await pumpPage(tester);

    await switchRoom(tester, down: true, unread: true);
    expect(openRoomId(tester), '!design:localhost');
    await switchRoom(tester, down: true, unread: true);
    expect(openRoomId(tester), '!ops:localhost');
    await switchRoom(tester, down: true, unread: true);
    expect(
      openRoomId(tester),
      '!ops:localhost',
      reason: 'opening a room reads it, so no other room is unread',
    );
  }, variant: desktop);

  testWidgets('follows the filter, even once the open room leaves it', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.tap(find.byKey(const ValueKey(RoomListFilter.unread)));
    await tester.pumpAndSettle();

    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!design:localhost');
    // Reading Design dropped it out of the unread filter.
    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!ops:localhost');
  }, variant: linux);

  testWidgets('follows the search', (tester) async {
    await pumpPage(tester);
    await tester.enterText(
      find.descendant(
        of: find.byType(RoomSearchBar),
        matching: find.byType(TextField),
      ),
      'o',
    );
    await tester.pumpAndSettle();

    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!random:localhost');
    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!ops:localhost');
  }, variant: linux);

  testWidgets('switches the room shown in a single pane', (tester) async {
    await pumpPage(tester, width: 500);
    await switchRoom(tester, down: true);
    expect(openRoomId(tester), '!general:localhost');

    await switchRoom(tester, down: true);

    expect(openRoomId(tester), '!design:localhost');
    expect(focusedComposerRoomId(), '!design:localhost');
  }, variant: linux);
}
