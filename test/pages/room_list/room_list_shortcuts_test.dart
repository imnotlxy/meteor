import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/pages/room_list/room_switcher.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';

import '../../support/fake_timeline.dart';

import 'package:meteor/shortcuts/app_shortcuts.dart';

import '../../support/test_settings.dart';

Map<String, Object?> _room(String id, String name) => {
  'id': id,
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

final _rooms = [
  _room('!general:localhost', 'General'),
  _room('!design:localhost', 'Design'),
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
/// to check that shortcuts keep working as rooms open, close and change
/// layout.
void main() {
  setUp(() => MeteorNative.instanceForTesting = _FakeNative());
  tearDown(() => MeteorNative.instanceForTesting = null);

  final linux = TargetPlatformVariant.only(TargetPlatform.linux);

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

  Future<void> pressPrimary(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  Future<void> switchTo(WidgetTester tester, String query) async {
    await pressPrimary(tester, LogicalKeyboardKey.keyK);
    expect(find.byType(RoomSwitcherDialog), findsOneWidget);
    await tester.enterText(
      find.descendant(
        of: find.byType(RoomSwitcherDialog),
        matching: find.byType(TextField),
      ),
      query,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(RoomSwitcherDialog), findsNothing);
  }

  /// The room whose composer has keyboard focus, if any.
  String? focusedComposerRoomId() {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context?.findAncestorStateOfType<EditableTextState>() == null) {
      return null;
    }
    return context!.findAncestorWidgetOfExactType<ChatRoomPage>()?.roomId;
  }

  testWidgets('switching rooms focuses the new room\'s composer', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);

    await switchTo(tester, 'design');
    expect(focusedComposerRoomId(), '!design:localhost');

    await switchTo(tester, 'general');
    expect(find.byType(ChatRoomPage), findsOneWidget);
    expect(focusedComposerRoomId(), '!general:localhost');
  }, variant: linux);

  testWidgets('shortcuts keep working after the focused room route closes', (
    tester,
  ) async {
    await pumpPage(tester, width: 500);
    await switchTo(tester, 'design');
    expect(focusedComposerRoomId(), '!design:localhost');

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsNothing);

    await switchTo(tester, 'general');
    expect(focusedComposerRoomId(), '!general:localhost');
  }, variant: linux);

  testWidgets('shortcuts follow the room across single and two pane layouts', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await switchTo(tester, 'design');

    await setWidth(tester, 500);
    expect(find.byType(ChatRoomPage), findsOneWidget);
    await pressPrimary(tester, LogicalKeyboardKey.keyK);
    expect(find.byType(RoomSwitcherDialog), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await switchTo(tester, 'general');
    expect(focusedComposerRoomId(), '!general:localhost');

    await setWidth(tester, 1200);
    expect(find.byType(ChatRoomPage), findsOneWidget);
    await switchTo(tester, 'design');
    expect(focusedComposerRoomId(), '!design:localhost');
  }, variant: linux);

  testWidgets('a room closed after collapsing to one pane stays closed '
      'across later resizes', (tester) async {
    await pumpPage(tester, width: 1200);
    await switchTo(tester, 'design');

    await setWidth(tester, 500);
    expect(find.byType(ChatRoomPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsNothing);

    await setWidth(tester, 1200);
    expect(find.byType(ChatRoomPage), findsNothing);
    await setWidth(tester, 500);
    expect(find.byType(ChatRoomPage), findsNothing);
    expect(find.text('Design'), findsOneWidget);
  }, variant: linux);

  testWidgets('Esc brings focus back to the composer from the room search', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await switchTo(tester, 'design');
    final search = find.descendant(
      of: find.byType(RoomSearchBar),
      matching: find.byType(TextField),
    );
    await tester.tap(search);
    await tester.pumpAndSettle();
    expect(focusedComposerRoomId(), isNull);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(focusedComposerRoomId(), '!design:localhost');
  }, variant: linux);
}
