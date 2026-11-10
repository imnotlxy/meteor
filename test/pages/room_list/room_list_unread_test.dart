import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';

import '../../support/test_settings.dart';

Map<String, Object?> _room(
  String name, {
  int unread = 0,
  int mentions = 0,
  bool isDirect = false,
  bool isMarkedUnread = false,
}) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': isDirect,
  'isSpace': false,
  'activeMembersCount': isDirect ? 2 : 3,
  'joinedMembersCount': isDirect ? 2 : 3,
  'unreadCount': unread,
  'unreadMentionsCount': mentions,
  'isMarkedUnread': isMarkedUnread,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

final _initialRooms = [
  _room('General', unread: 2),
  _room('Design', unread: 1, mentions: 1),
  _room('Alice', isDirect: true),
  _room('Archive'),
];

class _FakeNative extends FakeNative {
  _FakeNative()
    : super(
        rooms: _initialRooms,
        responses: {...chatRoomResponses, 'space_list': <Object>[]},
      );

  final _serverRooms = {
    for (final room in _initialRooms) room['id']! as String: room,
  };
  bool failMarks = false;

  /// Like the hub, a mark only completes once sync brought the flag back,
  /// unless a later change already replaced it there.
  bool echoMarks = true;

  /// Holds back marks (not clears) until completed.
  Completer<void>? markGate;

  List<(String, bool)> get markedUnread => [
    for (final args in argsOf('set_room_marked_unread'))
      (args['roomId']! as String, args['unread']! as bool),
  ];

  List<Object?> get markedRead => [
    for (final args in argsOf('mark_room_as_read')) args['roomId'],
  ];

  void emitSummary(Map<String, Object?> room) {
    _serverRooms[room['id']! as String] = room;
    emitRoom(room);
  }

  @override
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    if (name == 'set_room_marked_unread') {
      final roomId = args['roomId']! as String;
      final unread = args['unread']! as bool;
      if (unread) {
        await markGate?.future;
      }
      if (failMarks) {
        return const NativeCommandResult(
          ok: false,
          error: 'account data unavailable',
          json: null,
          bytes: null,
          errorCode: 'network',
        );
      }
      if (echoMarks) {
        emitSummary({..._serverRooms[roomId]!, 'isMarkedUnread': unread});
      }
    }
    return super.onCommand(name, args, payload);
  }
}

/// Checks the room list's unread, mention and direct filters and the manual
/// unread mark against a fake native layer, in both layouts.
void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  late NotificationCoordinator coordinator;
  final pendingOpenRoomId = ValueNotifier<NotificationTarget?>(null);

  Future<void> pumpPage(WidgetTester tester, {double width = 500}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    coordinator = NotificationCoordinator(
      settings: settings,
      taps: NotificationTapRouter(),
    );
    pendingOpenRoomId.value = null;
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: NotificationCoordinatorScope(
            coordinator: coordinator,
            child: RoomListPage(
              pendingNotificationTarget: pendingOpenRoomId,
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  FakeTimeline(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a background account never shows in the room list', (
    tester,
  ) async {
    native.emit('foreground_account', 'a');
    await pumpPage(tester);
    final other = _room('Other account');

    native.emitRooms([other], accountId: 'b');
    native.emitRoom({..._room('General'), 'name': 'Leaked'}, 'b');
    await tester.pumpAndSettle();

    expect(find.text('General'), findsOneWidget);
    expect(find.text('Other account'), findsNothing);
    expect(find.text('Leaked'), findsNothing);

    native.emit('foreground_account', 'b');
    native.emitRooms([other], accountId: 'b');
    await tester.pumpAndSettle();

    expect(find.text('Other account'), findsOneWidget);
    expect(find.text('General'), findsNothing);
  });

  Finder chip(RoomListFilter filter) => find.byKey(ValueKey(filter));

  String chipText(WidgetTester tester, RoomListFilter filter) {
    final label = tester.widget<FilterChip>(chip(filter)).label as Text;
    return label.data!;
  }

  Future<void> selectFilter(WidgetTester tester, RoomListFilter filter) async {
    await tester.tap(chip(filter));
    await tester.pumpAndSettle();
  }

  Future<void> chooseFromMenu(
    WidgetTester tester,
    String room,
    String label,
  ) async {
    await tester.longPress(find.text(room));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  final markedDot = find.byKey(const ValueKey('roomTileMarkedUnreadDot'));

  Finder listedRoom(String name) =>
      find.descendant(of: find.byType(RoomTile), matching: find.text(name));

  String? shownRoomId(WidgetTester tester) {
    final chatRoom = find.byType(ChatRoomPage);
    return chatRoom.evaluate().isEmpty
        ? null
        : tester.widget<ChatRoomPage>(chatRoom).roomId;
  }

  testWidgets('filters narrow the list and show their counts', (tester) async {
    await pumpPage(tester);

    expect(chipText(tester, RoomListFilter.unread), 'Unread 2');
    expect(chipText(tester, RoomListFilter.mentions), 'Mentions 1');
    // The number of direct chats is not news, so that chip has no count.
    expect(chipText(tester, RoomListFilter.direct), 'Direct');

    await selectFilter(tester, RoomListFilter.unread);
    expect(find.text('General'), findsOneWidget);
    expect(find.text('Design'), findsOneWidget);
    expect(find.text('Alice'), findsNothing);
    expect(find.text('Archive'), findsNothing);

    await selectFilter(tester, RoomListFilter.mentions);
    expect(find.text('Design'), findsOneWidget);
    expect(find.text('General'), findsNothing);

    await selectFilter(tester, RoomListFilter.unread);
    await selectFilter(tester, RoomListFilter.mentions);
    await selectFilter(tester, RoomListFilter.direct);
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('General'), findsNothing);

    await selectFilter(tester, RoomListFilter.direct);
    expect(find.text('Archive'), findsOneWidget);
    expect(find.text('General'), findsOneWidget);
  });

  testWidgets('the Chats destination counts the chats that wait, also from '
      'Spaces', (tester) async {
    await pumpPage(tester);
    Finder chatsBadge(String count) => find.descendant(
      of: find.byType(NavigationBar),
      matching: find.text(count),
    );
    expect(chatsBadge('2'), findsOneWidget);

    await tester.tap(find.text('Spaces'));
    await tester.pumpAndSettle();
    native.emitSummary(_room('Archive', unread: 1));
    native.emitSummary({..._room('Invite'), 'isInvited': true});
    await tester.pumpAndSettle();
    expect(chatsBadge('4'), findsOneWidget);

    native.emitSummary(_room('General'));
    native.emitSummary(_room('Design'));
    native.emitSummary(_room('Archive'));
    native.emitSummary(_room('Invite'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Badge>(
            find
                .descendant(
                  of: find.byType(NavigationBar),
                  matching: find.byType(Badge),
                )
                .first,
          )
          .isLabelVisible,
      isFalse,
    );
  });

  for (final (layout, width, sheet) in [
    ('single-pane', 500.0, BottomSheet),
    ('two-pane', 1000.0, Dialog),
  ]) {
    testWidgets(
      'new chat options come in a ${sheet == Dialog ? 'dialog' : 'bottom sheet'} ($layout)',
      (tester) async {
        await pumpPage(tester, width: width);
        await tester.tap(find.byType(FloatingActionButton));
        await tester.pumpAndSettle();

        expect(
          find.descendant(
            of: find.byType(sheet),
            matching: find.text('Discover'),
          ),
          findsOneWidget,
        );
      },
    );
  }

  testWidgets('filters combine with the name search', (tester) async {
    await pumpPage(tester);
    await selectFilter(tester, RoomListFilter.unread);

    await tester.enterText(find.byType(SearchBar), 'gen');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(find.text('General'), findsOneWidget);
    expect(find.text('Design'), findsNothing);
    expect(chipText(tester, RoomListFilter.unread), 'Unread 1');
    expect(chipText(tester, RoomListFilter.mentions), 'Mentions');

    await tester.enterText(find.byType(SearchBar), 'alice');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('No rooms match “alice”'), findsOneWidget);
    expect(find.text('Clear the filter to see all chats.'), findsOneWidget);
  });

  testWidgets('a new message updates the filtered list and counts live', (
    tester,
  ) async {
    await pumpPage(tester);
    await selectFilter(tester, RoomListFilter.mentions);
    expect(find.text('General'), findsNothing);

    native.emitSummary(_room('General', unread: 3, mentions: 1));
    await tester.pumpAndSettle();

    expect(find.text('General'), findsOneWidget);
    expect(chipText(tester, RoomListFilter.mentions), 'Mentions 2');

    native.emitSummary(_room('General'));
    native.emitSummary(_room('Design'));
    await tester.pumpAndSettle();
    expect(find.text('No unread mentions'), findsOneWidget);
    expect(chipText(tester, RoomListFilter.unread), 'Unread');
  });

  testWidgets('marking a read room unread shows a dot without a count', (
    tester,
  ) async {
    await pumpPage(tester);
    await selectFilter(tester, RoomListFilter.unread);
    await selectFilter(tester, RoomListFilter.unread);

    await chooseFromMenu(tester, 'Archive', 'Mark as unread');

    expect(native.markedUnread, [('!archive:localhost', true)]);
    expect(markedDot, findsOneWidget);
    expect(chipText(tester, RoomListFilter.unread), 'Unread 3');

    await selectFilter(tester, RoomListFilter.unread);
    expect(find.text('Archive'), findsOneWidget);

    // The synced flag keeps the room marked once the local override is gone.
    native.emitSummary(_room('Archive', isMarkedUnread: true));
    await tester.pumpAndSettle();
    expect(markedDot, findsOneWidget);

    await chooseFromMenu(tester, 'Archive', 'Remove unread mark');
    expect(native.markedUnread.last, ('!archive:localhost', false));
  });

  testWidgets('rooms with unread messages offer no unread mark', (
    tester,
  ) async {
    await pumpPage(tester);

    await tester.longPress(find.text('General'));
    await tester.pumpAndSettle();

    expect(find.text('Mark as unread'), findsNothing);
    expect(find.text('Remove unread mark'), findsNothing);
  });

  testWidgets('a failed mark reverts the dot', (tester) async {
    await pumpPage(tester);
    native.failMarks = true;

    await chooseFromMenu(tester, 'Archive', 'Mark as unread');

    expect(native.markedUnread, [('!archive:localhost', true)]);
    expect(markedDot, findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  for (final width in [500.0, 1200.0]) {
    final layout = width < 1000 ? 'single-pane' : 'two-pane';
    testWidgets('opening a marked room clears its mark ($layout)', (
      tester,
    ) async {
      await pumpPage(tester, width: width);
      native.emitSummary(_room('Archive', isMarkedUnread: true));
      await tester.pumpAndSettle();
      await selectFilter(tester, RoomListFilter.unread);
      expect(markedDot, findsOneWidget);

      await tester.tap(find.text('Archive'));
      await tester.pumpAndSettle();

      expect(markedDot, findsNothing);
      // The empty chat sends no read receipt, so opening clears the mark.
      expect(native.markedRead, isEmpty);
      expect(native.markedUnread, [('!archive:localhost', false)]);
      // Reading the room drops it out of the filter right away; in two-pane
      // its chat stays open beside the list.
      expect(listedRoom('Archive'), findsNothing);
      if (width >= 1000) {
        expect(shownRoomId(tester), '!archive:localhost');
      } else {
        tester.state<NavigatorState>(find.byType(Navigator)).pop();
        await tester.pumpAndSettle();
      }

      native.emitSummary(_room('Archive'));
      await tester.pumpAndSettle();
      expect(markedDot, findsNothing);
      expect(chipText(tester, RoomListFilter.unread), 'Unread 2');
      expect(listedRoom('Archive'), findsNothing);
    });
  }

  testWidgets(
    'a mark the server no longer holds once it answers shows no dot',
    (tester) async {
      await pumpPage(tester);
      native.echoMarks = false;

      await chooseFromMenu(tester, 'Archive', 'Mark as unread');

      expect(native.markedUnread, [('!archive:localhost', true)]);
      expect(markedDot, findsNothing);
    },
  );

  testWidgets('opening a room while marking it leaves no dot behind', (
    tester,
  ) async {
    await pumpPage(tester);
    native
      ..echoMarks = false
      ..markGate = Completer<void>();

    await chooseFromMenu(tester, 'Archive', 'Mark as unread');
    expect(markedDot, findsOneWidget);

    await tester.tap(find.text('Archive'));
    await tester.pumpAndSettle();
    expect(native.markedUnread, [
      ('!archive:localhost', true),
      ('!archive:localhost', false),
    ]);

    // Sync merged the mark and the clear, so only the final flag arrives.
    native.markGate!.complete();
    native.emitSummary(_room('Archive'));
    await tester.pumpAndSettle();
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();

    expect(markedDot, findsNothing);
    expect(chipText(tester, RoomListFilter.unread), 'Unread 2');
  });

  Future<void> openRowMenu(WidgetTester tester, String room) async {
    await tester.longPress(listedRoom(room));
    await tester.pumpAndSettle();
  }

  Future<void> closeMenu(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
  }

  PopupMenuItem<Object?> menuEntry(WidgetTester tester, String label) =>
      tester.widget(
        find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((widget) => widget is PopupMenuItem),
        ),
      );

  testWidgets('a row runs what the list offers now once another room opens '
      '(two-pane)', (tester) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(listedRoom('Archive'));
    await tester.pumpAndSettle();
    await openRowMenu(tester, 'Archive');
    expect(find.text('Mark as unread'), findsNothing);
    await closeMenu(tester);

    await tester.tap(listedRoom('Alice'));
    await tester.pumpAndSettle();
    await openRowMenu(tester, 'Archive');
    await tester.tap(find.text('Mark as unread'));
    await tester.pumpAndSettle();

    expect(native.markedUnread, [('!archive:localhost', true)]);
    expect(markedDot, findsOneWidget);
  });

  testWidgets('a row shows a mark while it is written and lets go after', (
    tester,
  ) async {
    await pumpPage(tester);
    native.markGate = Completer<void>();

    await chooseFromMenu(tester, 'Archive', 'Mark as unread');
    await openRowMenu(tester, 'Archive');
    expect(menuEntry(tester, 'Remove unread mark').enabled, isFalse);
    await closeMenu(tester);

    native.markGate!.complete();
    await tester.pumpAndSettle();
    await openRowMenu(tester, 'Archive');
    expect(menuEntry(tester, 'Remove unread mark').enabled, isTrue);
    await tester.tap(find.text('Remove unread mark'));
    await tester.pumpAndSettle();

    expect(native.markedUnread, [
      ('!archive:localhost', true),
      ('!archive:localhost', false),
    ]);
    expect(markedDot, findsNothing);
  });

  bool isHighlighted(WidgetTester tester, String name) {
    final tile = find.ancestor(
      of: listedRoom(name),
      matching: find.byType(AnimatedContainer),
    );
    final decoration =
        tester.widget<AnimatedContainer>(tile.first).decoration!
            as ShapeDecoration;
    return decoration.color!.a > 0;
  }

  bool hasFocus(WidgetTester tester, String name) =>
      Focus.of(tester.element(listedRoom(name))).hasFocus;

  testWidgets('the open room leaves a filter it no longer matches (two-pane)', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await selectFilter(tester, RoomListFilter.unread);

    await tester.tap(listedRoom('General'));
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!general:localhost');
    expect(listedRoom('General'), findsNothing);
    expect(isHighlighted(tester, 'Design'), isFalse);

    await tester.tap(listedRoom('Design'));
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!design:localhost');
    expect(find.text('No unread chats'), findsOneWidget);

    await selectFilter(tester, RoomListFilter.unread);
    expect(shownRoomId(tester), '!design:localhost');
    expect(isHighlighted(tester, 'Design'), isTrue);
    expect(isHighlighted(tester, 'General'), isFalse);
  });

  testWidgets('the room list comes back filtered after leaving a room '
      '(single-pane)', (tester) async {
    await pumpPage(tester);
    await selectFilter(tester, RoomListFilter.unread);

    await tester.tap(listedRoom('General'));
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!general:localhost');

    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), isNull);
    expect(listedRoom('General'), findsNothing);

    await tester.tap(listedRoom('Design'));
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!design:localhost');
    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(find.text('No unread chats'), findsOneWidget);
  });

  for (final width in [500.0, 1200.0]) {
    final layout = width < 1000 ? 'single-pane' : 'two-pane';
    testWidgets('focus moves on when the room opened from the keyboard leaves '
        'the filter ($layout)', (tester) async {
      await pumpPage(tester, width: width);
      native.emitSummary(_room('Archive', unread: 1));
      await tester.pumpAndSettle();
      await selectFilter(tester, RoomListFilter.unread);
      expect(listedRoom('Archive'), findsOneWidget);

      Focus.of(tester.element(listedRoom('Design'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(shownRoomId(tester), '!design:localhost');
      if (width < 1000) {
        tester.state<NavigatorState>(find.byType(Navigator)).pop();
        await tester.pumpAndSettle();
      }

      // Archive moved up into Design's place in the list.
      expect(listedRoom('Design'), findsNothing);
      expect(hasFocus(tester, 'Archive'), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(hasFocus(tester, 'General'), isTrue);
    });
  }

  testWidgets('a focused room keeps focus when another one leaves the filter '
      'above it', (tester) async {
    await pumpPage(tester, width: 1200);
    native.emitSummary(_room('Archive', unread: 1));
    await tester.pumpAndSettle();
    await selectFilter(tester, RoomListFilter.unread);

    Focus.of(tester.element(listedRoom('Design'))).requestFocus();
    await tester.pump();
    await tester.tap(listedRoom('General'));
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!general:localhost');

    // Design moved up into General's place and kept its focus.
    expect(listedRoom('General'), findsNothing);
    expect(hasFocus(tester, 'Design'), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(hasFocus(tester, 'Archive'), isTrue);
  });

  testWidgets('a notification for another room switches the open chat '
      '(single-pane)', (tester) async {
    await pumpPage(tester);
    await tester.tap(listedRoom('General'));
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!general:localhost');

    pendingOpenRoomId.value = const NotificationTarget(
      roomId: '!design:localhost',
    );
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!design:localhost');
    expect(coordinator.activeRoomId, '!design:localhost');

    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), isNull);
    expect(coordinator.activeRoomId, isNull);

    // Design is no longer treated as open, so its new messages count again.
    native.emitSummary(_room('Design', unread: 4));
    await tester.pumpAndSettle();
    expect(chipText(tester, RoomListFilter.unread), 'Unread 2');
    expect(
      find.descendant(of: find.byType(RoomTile), matching: find.text('4')),
      findsOneWidget,
    );
  });

  testWidgets('a notification opens its room at the message it is about', (
    tester,
  ) async {
    await pumpPage(tester);

    pendingOpenRoomId.value = const NotificationTarget(
      roomId: '!design:localhost',
      eventId: r'$news',
    );
    await tester.pumpAndSettle();

    final page = tester.widget<ChatRoomPage>(find.byType(ChatRoomPage));
    expect(page.initialJumpEventId, r'$news');
  });

  testWidgets('a notification of an invite stays with the list, where it is '
      'answered, as nothing can be sent from it', (tester) async {
    await pumpPage(tester);
    native.emitSummary({..._room('Invite'), 'isInvited': true});
    await tester.pumpAndSettle();

    pendingOpenRoomId.value = const NotificationTarget(
      roomId: '!invite:localhost',
    );
    await tester.pumpAndSettle();

    expect(shownRoomId(tester), isNull);
    expect(listedRoom('Invite'), findsOneWidget);
  });

  testWidgets('a notification ahead of its room waits to learn it is a chat', (
    tester,
  ) async {
    await pumpPage(tester);

    pendingOpenRoomId.value = const NotificationTarget(
      roomId: '!late:localhost',
    );
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), isNull);

    native.emitSummary(_room('Late'));
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!late:localhost');
    expect(pendingOpenRoomId.value, isNull);
  });

  testWidgets('a notification ahead of its room never opens an invite', (
    tester,
  ) async {
    await pumpPage(tester);

    pendingOpenRoomId.value = const NotificationTarget(
      roomId: '!late:localhost',
    );
    await tester.pumpAndSettle();
    native.emitSummary({..._room('Late'), 'isInvited': true});
    await tester.pumpAndSettle();

    expect(shownRoomId(tester), isNull);
    expect(listedRoom('Late'), findsOneWidget);
    expect(pendingOpenRoomId.value, isNull);
  });

  testWidgets('a room opened meanwhile outranks a notification still waiting '
      'for its room', (tester) async {
    await pumpPage(tester);

    pendingOpenRoomId.value = const NotificationTarget(
      roomId: '!late:localhost',
    );
    await tester.pumpAndSettle();
    await tester.tap(listedRoom('General'));
    await tester.pumpAndSettle();
    native.emitSummary(_room('Late'));
    await tester.pumpAndSettle();

    expect(shownRoomId(tester), '!general:localhost');
  });

  testWidgets('a notification closes pages stacked on the open chat '
      '(single-pane)', (tester) async {
    await pumpPage(tester);
    await tester.tap(listedRoom('General'));
    await tester.pumpAndSettle();
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Room details')),
            ),
          ),
    );
    await tester.pumpAndSettle();

    pendingOpenRoomId.value = const NotificationTarget(
      roomId: '!design:localhost',
    );
    await tester.pumpAndSettle();
    expect(find.text('Room details'), findsNothing);
    expect(shownRoomId(tester), '!design:localhost');
  });

  testWidgets('a notification leaves a page that refuses to close '
      '(single-pane)', (tester) async {
    await pumpPage(tester);
    await tester.tap(listedRoom('General'));
    await tester.pumpAndSettle();
    var closeAttempts = 0;
    unawaited(
      tester
          .state<NavigatorState>(find.byType(Navigator))
          .push(
            MaterialPageRoute<void>(
              builder: (_) => PopScope(
                canPop: false,
                onPopInvokedWithResult: (didPop, _) {
                  if (!didPop) closeAttempts++;
                },
                child: const Scaffold(body: Text('Unsaved edit')),
              ),
            ),
          ),
    );
    await tester.pumpAndSettle();

    pendingOpenRoomId.value = const NotificationTarget(
      roomId: '!design:localhost',
    );
    await tester.pumpAndSettle();
    expect(closeAttempts, 1);
    expect(find.text('Unsaved edit'), findsOneWidget);

    tester.state<NavigatorState>(find.byType(Navigator)).pop();
    await tester.pumpAndSettle();
    expect(shownRoomId(tester), '!general:localhost');
  });
}
