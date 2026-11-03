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
import 'package:meteor/shortcuts/app_shortcuts.dart';

import '../../support/fake_timeline.dart';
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

final _general = _room('!general:localhost', 'General');
final _design = _room('!design:localhost', 'Design');

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  List<Map<String, Object?>> rooms = [_general, _design];

  /// Holds back `room_list` answers (with the rooms at request time) until
  /// completed.
  Completer<void>? roomListGate;

  /// Holds back `leave_room` until completed.
  Completer<void>? leaveGate;

  @override
  Stream<NativeEvent> get events => _events.stream;

  void push(String name, Object? payload) =>
      _events.add(NativeEvent(name: name, payload: payload));

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    String? json;
    switch (name) {
      case 'room_list':
        final answer = jsonEncode(rooms);
        await roomListGate?.future;
        json = answer;
      case 'leave_room':
        await leaveGate?.future;
      case 'space_list':
        json = '[]';
      case 'knock_requests':
        json = jsonEncode({'roomId': args['roomId'], 'requests': <Object>[]});
      case 'own_membership':
        json = jsonEncode({'roomId': args['roomId'], 'membership': 'joined'});
      case 'pinned_messages':
        json = jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        });
      case 'room_identity_warnings':
        json = jsonEncode({'roomId': args['roomId'], 'warnings': <Object>[]});
      case 'typing_users':
        json = jsonEncode({'roomId': args['roomId'], 'users': <Object>[]});
    }
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

/// Runs the real room list against a fake native layer to check that its
/// state stays consistent across layouts, room switches, leaving and
/// concurrent room list updates.
void main() {
  late _FakeNative native;
  setUp(() => MeteorNative.instanceForTesting = native = _FakeNative());
  tearDown(() => MeteorNative.instanceForTesting = null);

  final linux = TargetPlatformVariant.only(TargetPlatform.linux);

  Future<void> pumpPage(
    WidgetTester tester, {
    required double width,
    bool settle = true,
  }) async {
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
    if (settle) {
      await tester.pumpAndSettle();
    }
  }

  Future<void> setWidth(WidgetTester tester, double width) async {
    tester.view.physicalSize = Size(width, 800);
    await tester.pumpAndSettle();
  }

  Finder roomTile(String name) =>
      find.descendant(of: find.byType(ListView), matching: find.text(name));

  String searchFieldText(WidgetTester tester) => tester
      .widget<TextField>(
        find.descendant(
          of: find.byType(RoomSearchBar),
          matching: find.byType(TextField),
        ),
      )
      .controller!
      .text;

  group('search', () {
    Future<void> search(WidgetTester tester, String query) async {
      await tester.enterText(
        find.descendant(
          of: find.byType(RoomSearchBar),
          matching: find.byType(TextField),
        ),
        query,
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 400));
    }

    for (final (from, to) in [(1200.0, 500.0), (500.0, 1200.0)]) {
      testWidgets('field and filter agree after resizing $from -> $to', (
        tester,
      ) async {
        await pumpPage(tester, width: from);
        await search(tester, 'des');
        expect(roomTile('General'), findsNothing);
        expect(roomTile('Design'), findsOneWidget);

        await setWidth(tester, to);
        expect(searchFieldText(tester), 'des');
        expect(roomTile('General'), findsNothing);
        expect(roomTile('Design'), findsOneWidget);

        await tester.tap(find.byTooltip('Clear search'));
        await tester.pumpAndSettle(const Duration(milliseconds: 400));
        expect(searchFieldText(tester), isEmpty);
        expect(roomTile('General'), findsOneWidget);
      }, variant: linux);
    }

    testWidgets('a query typed just before resizing still filters', (
      tester,
    ) async {
      await pumpPage(tester, width: 1200);
      await tester.enterText(
        find.descendant(
          of: find.byType(RoomSearchBar),
          matching: find.byType(TextField),
        ),
        'des',
      );
      await setWidth(tester, 500);
      await tester.pumpAndSettle(const Duration(milliseconds: 400));

      expect(searchFieldText(tester), 'des');
      expect(roomTile('General'), findsNothing);
    }, variant: linux);
  });

  group('composer focus', () {
    Future<void> switchTo(WidgetTester tester, String query) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(RoomSwitcherDialog),
          matching: find.byType(TextField),
        ),
        query,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
    }

    bool composerFocused() {
      final context = FocusManager.instance.primaryFocus?.context;
      return context?.findAncestorStateOfType<EditableTextState>() != null &&
          context!.findAncestorWidgetOfExactType<ChatRoomPage>() != null;
    }

    for (final width in [1200.0, 500.0]) {
      testWidgets(
        'only the room switcher\'s own open focuses the composer at $width',
        (tester) async {
          await pumpPage(tester, width: width);
          await switchTo(tester, 'design');
          expect(composerFocused(), isTrue);

          if (width < 840) {
            await tester.tap(find.byIcon(Icons.arrow_back));
            await tester.pumpAndSettle();
          } else {
            await tester.tap(roomTile('General'));
            await tester.pumpAndSettle();
          }
          await tester.tap(roomTile('Design'));
          await tester.pumpAndSettle();

          expect(find.byType(ChatRoomPage), findsOneWidget);
          expect(composerFocused(), isFalse);
        },
        variant: linux,
      );
    }
  });

  group('leaving from the single-pane room page', () {
    Future<void> openGeneralAndLeave(WidgetTester tester) async {
      await pumpPage(tester, width: 500);
      await tester.tap(roomTile('General'));
      await tester.pumpAndSettle();
      native.leaveGate = Completer();
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Leave room'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Leave'));
      await tester.pumpAndSettle();
    }

    testWidgets('shows the leave as pending', (tester) async {
      await openGeneralAndLeave(tester);

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      expect(find.text('Leaving room…'), findsOneWidget);
      expect(find.text('Leave room'), findsNothing);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();

      native.leaveGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(ChatRoomPage), findsNothing);
      expect(roomTile('General'), findsNothing);
      expect(roomTile('Design'), findsOneWidget);
    }, variant: linux);

    testWidgets('keeps a page opened on top of the room', (tester) async {
      await openGeneralAndLeave(tester);
      unawaited(
        tester
            .state<NavigatorState>(find.byType(Navigator).first)
            .push(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('On top')),
              ),
            ),
      );
      await tester.pumpAndSettle();

      native.leaveGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('On top'), findsOneWidget);
    }, variant: linux);
  });

  group('room list refresh', () {
    final added = _room('!added:localhost', 'Added');

    testWidgets('an answer older than a pushed list is dropped', (
      tester,
    ) async {
      native.roomListGate = Completer();
      await pumpPage(tester, width: 1200, settle: false);

      native.push('room_list', [_general, _design, added]);
      await tester.pumpAndSettle();
      expect(roomTile('Added'), findsOneWidget);

      native.roomListGate!.complete();
      await tester.pumpAndSettle();
      expect(roomTile('Added'), findsOneWidget);
    }, variant: linux);

    testWidgets('a summary pushed meanwhile wins over the answer', (
      tester,
    ) async {
      native.roomListGate = Completer();
      await pumpPage(tester, width: 1200, settle: false);

      native.push('room_summary', {..._design, 'name': 'Design renamed'});
      await tester.pumpAndSettle();

      native.roomListGate!.complete();
      await tester.pumpAndSettle();
      expect(roomTile('Design renamed'), findsOneWidget);
      expect(roomTile('General'), findsOneWidget);
    }, variant: linux);

    testWidgets('a room first pushed meanwhile survives the answer', (
      tester,
    ) async {
      native.roomListGate = Completer();
      await pumpPage(tester, width: 1200, settle: false);

      native.push('room_summary', added);
      await tester.pumpAndSettle();
      expect(roomTile('Added'), findsOneWidget);

      native.roomListGate!.complete();
      await tester.pumpAndSettle();
      expect(roomTile('Added'), findsOneWidget);
      expect(roomTile('General'), findsOneWidget);
    }, variant: linux);
  });
}
