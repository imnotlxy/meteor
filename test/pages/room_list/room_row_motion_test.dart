import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_row_motion.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/notification_coordinator.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/widgets/veil_transition.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

/// A room whose latest message is from [time], which is what orders the
/// list: the later, the higher.
Map<String, Object?> _room(
  String name,
  int time, {
  bool isPinned = false,
  double? order,
}) => {
  'id': '!${name.toLowerCase().replaceAll(' ', '-')}:localhost',
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': isPinned,
  'isLowPriority': false,
  'favouriteOrder': ?order,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'lastMessage': {
    'eventId': '\$$name-$time',
    'preview': {'type': 'text', 'body': 'hello'},
    'timestampMillis': time,
    'senderId': '@bob:localhost',
    'senderName': 'Bob',
    'isOwnMessage': false,
    'isSystem': false,
    'isMention': false,
    'isReplacement': false,
  },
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

const _latest = 1000000;

/// "Room 0" is listed first, "Room 1" after it, and so on.
List<Map<String, Object?>> _rooms(int count) => [
  for (var index = 0; index < count; index++)
    _room('Room $index', _latest - index * 1000),
];

const _shift = Duration(milliseconds: 300);
const _comeOrGo = Duration(milliseconds: 200);

/// Checks how the room list's rows get from one order to the next: which
/// changes they follow by moving, and which apply at once.
void main() {
  late FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(
    WidgetTester tester,
    List<Map<String, Object?>>? rooms, {
    bool reducedMotion = false,
    double width = 500,
  }) async {
    native = FakeNative(rooms: rooms, responses: {'space_list': <Object>[]});
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    if (reducedMotion) {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
    }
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
    if (rooms == null) {
      // The list goes on loading, which never settles.
      await tester.pump(const Duration(seconds: 1));
    } else {
      await tester.pumpAndSettle();
    }
  }

  /// Rust's events reach the page between frames, so that the next frame is
  /// the one that takes the change.
  Future<void> emitRoom(WidgetTester tester, Map<String, Object?> room) async {
    native.emitRoom(room);
    await tester.idle();
  }

  Future<void> emitRooms(
    WidgetTester tester,
    List<Map<String, Object?>> rooms,
  ) async {
    native.emitRooms(rooms, wholeList: true);
    await tester.idle();
  }

  Finder tile(String name) => find.byWidgetPredicate(
    (widget) => widget is RoomTile && widget.room.name == name,
  );
  double top(WidgetTester tester, String name) =>
      tester.getTopLeft(tile(name)).dy;
  Map<String, double> tops(WidgetTester tester) => {
    for (final tile in tester.widgetList<RoomTile>(find.byType(RoomTile)))
      tile.room.name: top(tester, tile.room.name),
  };
  List<String> listed(WidgetTester tester) => [
    for (final tile in tester.widgetList<RoomTile>(find.byType(RoomTile)))
      tile.room.name,
  ];
  Finder growing(String name) => find.ancestor(
    // A row of no height counts as off stage.
    of: find.byWidgetPredicate(
      (widget) => widget is RoomTile && widget.room.name == name,
      skipOffstage: false,
    ),
    matching: find.byType(SizeTransition, skipOffstage: false),
  );
  final leaving = find.byType(LeavingRoomRow);
  ColorScheme colors(WidgetTester tester) =>
      Theme.of(tester.element(find.byType(RoomListPage))).colorScheme;
  Color ground(WidgetTester tester) => colors(tester).surface;

  /// The frame that takes the change, and the one its moves start to run in.
  Future<void> pumpChange(WidgetTester tester) async {
    await tester.pump();
    await tester.pump();
  }

  /// An animation is at its end when its time is up, and done with the tick
  /// after that; then its row is built once more without it.
  Future<void> pumpEnd(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
  }

  /// Nothing is left to run, and no frame is asked for.
  void expectStill(WidgetTester tester) {
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  }

  testWidgets('a room with a new message slides to the top past the rooms '
      'that make way for it', (tester) async {
    await pumpPage(tester, _rooms(6));
    final before = tops(tester);
    final rowHeight = before['Room 1']! - before['Room 0']!;

    await emitRoom(tester, _room('Room 3', _latest + 1000));
    await pumpChange(tester);

    expect(listed(tester).first, 'Room 3');
    expect(tops(tester), before, reason: 'the rows start where they were');

    await tester.pump(_shift ~/ 2);
    expect(top(tester, 'Room 3'), lessThan(before['Room 3']!));
    expect(top(tester, 'Room 3'), greaterThan(before['Room 0']!));
    for (final passed in ['Room 0', 'Room 1', 'Room 2']) {
      expect(top(tester, passed), greaterThan(before[passed]!));
      expect(top(tester, passed), lessThan(before[passed]! + rowHeight));
    }
    for (final below in ['Room 4', 'Room 5']) {
      expect(top(tester, below), before[below]);
    }

    await tester.pump(_shift ~/ 3);
    expect(top(tester, 'Room 3'), greaterThan(before['Room 0']!));
    expect(top(tester, 'Room 0'), lessThan(before['Room 1']!));

    await tester.pump(_shift ~/ 6);
    expect(top(tester, 'Room 3'), before['Room 0']);
    for (final passed in ['Room 0', 'Room 1', 'Room 2']) {
      expect(top(tester, passed), before[passed]! + rowHeight);
    }
    await pumpEnd(tester);
    expectStill(tester);
  });

  /// The room whose row takes a pointer at [position].
  String? roomAt(WidgetTester tester, Offset position) {
    final hit = {
      for (final entry in tester.hitTestOnBinding(position).path) entry.target,
    };
    for (final element in find.byType(RoomTile).evaluate()) {
      if (hit.contains(element.renderObject)) {
        return (element.widget as RoomTile).room.name;
      }
    }
    return null;
  }

  /// Down the whole list a pointer meets the row that is painted there,
  /// which of two that overlap is the one further down in the list.
  void expectHitsWhatShows(WidgetTester tester) {
    final list = tester.getRect(find.byType(CustomScrollView));
    final shown = {
      for (final name in listed(tester)) name: tester.getRect(tile(name)),
    };
    for (var y = list.top + 2; y < list.bottom; y += 6) {
      final position = Offset(list.center.dx, y);
      final onTop = shown.keys
          .where((name) => shown[name]!.contains(position))
          .lastOrNull;
      expect(roomAt(tester, position), onTop, reason: 'at $position');
    }
  }

  testWidgets('a moving row takes the pointer where it shows, not in the '
      'place it is going to', (tester) async {
    await pumpPage(tester, _rooms(6));
    final before = {
      for (final name in listed(tester)) name: tester.getCenter(tile(name)),
    };
    expectHitsWhatShows(tester);

    await emitRoom(tester, _room('Room 3', _latest + 1000));
    await pumpChange(tester);

    for (final MapEntry(key: name, value: center) in before.entries) {
      expect(roomAt(tester, center), name);
    }
    expectHitsWhatShows(tester);

    for (var step = 0; step < 6; step++) {
      await tester.pump(_shift ~/ 6);
      expectHitsWhatShows(tester);
    }
    expect(roomAt(tester, before['Room 0']!), 'Room 3');
    expect(roomAt(tester, before['Room 3']!), 'Room 2');
  });

  for (final order in [
    // The first and the last room change places over the two that stay.
    [3, 1, 2, 0],
    // The first room passes the second on their way down.
    [3, 4, 5, 1, 0, 2],
  ]) {
    testWidgets('of rows that cross on their way to the order $order, the '
        'one further down in the list takes the pointer', (tester) async {
      await pumpPage(tester, _rooms(order.length));

      await emitRooms(tester, [
        for (final (place, room) in order.indexed)
          _room('Room $room', _latest - place * 1000),
      ]);
      await pumpChange(tester);
      expect(listed(tester), [for (final room in order) 'Room $room']);

      for (var step = 0; step < 10; step++) {
        expectHitsWhatShows(tester);
        await tester.pump(_shift ~/ 10);
      }
      expectHitsWhatShows(tester);
    });
  }

  testWidgets('a moving favourite takes the pointer where it shows', (
    tester,
  ) async {
    await pumpPage(tester, [
      _room('Favourite 0', _latest, isPinned: true, order: 0.1),
      _room('Favourite 1', _latest, isPinned: true, order: 0.2),
      _room('Favourite 2', _latest, isPinned: true, order: 0.3),
      ..._rooms(2),
    ]);
    final shown = tester.getCenter(tile('Favourite 2'));

    await emitRoom(
      tester,
      _room('Favourite 2', _latest, isPinned: true, order: 0.05),
    );
    await pumpChange(tester);

    expect(roomAt(tester, shown), 'Favourite 2');
    expectHitsWhatShows(tester);
    await tester.pump(_shift ~/ 2);
    expectHitsWhatShows(tester);
  });

  /// Where the semantics tree has the node that speaks for the row of
  /// [name], which is the one to tap.
  Rect semanticRect(WidgetTester tester, String name) {
    final row = tester.getSemantics(find.text(name));
    var rect = row.rect;
    for (SemanticsNode? node = row; node != null; node = node.parent) {
      if (node.transform case final transform?) {
        rect = MatrixUtils.transformRect(transform, rect);
      }
    }
    return rect;
  }

  void expectSemanticsWhereRowsShow(WidgetTester tester) {
    for (final name in listed(tester)) {
      expect(
        semanticRect(tester, name).top,
        moreOrLessEquals(top(tester, name), epsilon: 0.01),
        reason: name,
      );
    }
  }

  testWidgets('a moving row is where it shows to what asks for its place, '
      'and to the semantics tree', (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpPage(tester, _rooms(6));
    final before = tops(tester);
    final names = listed(tester);
    double inRow(String name) => tester
        .renderObject<RenderBox>(tile(name))
        .globalToLocal(Offset(250, top(tester, name) + 10))
        .dy;
    expectSemanticsWhereRowsShow(tester);

    await emitRoom(tester, _room('Room 3', _latest + 1000));
    await tester.pump();
    expect(tops(tester), before);
    expectSemanticsWhereRowsShow(tester);
    await tester.pump();
    expect(tops(tester), before);
    expectSemanticsWhereRowsShow(tester);

    for (var step = 0; step < 3; step++) {
      await tester.pump(_shift ~/ 4);
      expect(top(tester, 'Room 3'), lessThan(before['Room 3']!));
      expect(top(tester, 'Room 3'), greaterThan(before['Room 0']!));
      expect(top(tester, 'Room 0'), greaterThan(before['Room 0']!));
      expect(top(tester, 'Room 0'), lessThan(before['Room 1']!));
      for (final name in names) {
        expect(inRow(name), 10, reason: name);
      }
      expectSemanticsWhereRowsShow(tester);
    }

    await tester.pump(_shift);
    await pumpEnd(tester);
    expect(top(tester, 'Room 3'), before['Room 0']);
    expectSemanticsWhereRowsShow(tester);
    semantics.dispose();
  });

  testWidgets('a right click on a moving row opens the menu of that row '
      'where the pointer is', (tester) async {
    await pumpPage(tester, _rooms(6));
    await emitRoom(tester, _room('Room 3', _latest + 1000));
    await pumpChange(tester);
    await tester.pump(_shift ~/ 2);
    final position = tester.getCenter(tile('Room 3'));
    expect(roomAt(tester, position), 'Room 3');

    await tester.tapAt(
      position,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    final menu = tester.getRect(find.byType(IntrinsicWidth));
    // The narrow window leaves the menu no room to the pointer's right.
    expect(menu.top, position.dy);
    expect(menu.left, lessThan(position.dx));
    expect(menu.right, greaterThan(position.dx));

    await tester.tap(find.text('Mark as unread'));
    await tester.pumpAndSettle();
    expect(native.commands.last.args['roomId'], '!room-3:localhost');
  });

  testWidgets('a row that moves again mid-way goes on from where it is', (
    tester,
  ) async {
    await pumpPage(tester, _rooms(6));
    final before = tops(tester);
    await emitRoom(tester, _room('Room 3', _latest + 1000));
    await pumpChange(tester);
    await tester.pump(_shift ~/ 2);
    final midWay = tops(tester);

    await emitRoom(tester, _room('Room 5', _latest + 2000));
    await pumpChange(tester);

    expect(tops(tester), midWay);
    await tester.pump(_shift);
    expect(top(tester, 'Room 5'), before['Room 0']);
    expect(top(tester, 'Room 3'), before['Room 1']);
    expect(top(tester, 'Room 0'), before['Room 2']);
  });

  testWidgets('beside an open pane rooms fade in from and out into the color '
      'the list lies on there', (tester) async {
    await pumpPage(tester, _rooms(4), width: 1200);
    Color fadesOver(Finder row) => tester
        .widget<VeilTransition>(
          find.descendant(of: row, matching: find.byType(VeilTransition)).first,
        )
        .color;

    await emitRoom(tester, _room('New', _latest - 500));
    await tester.pump();
    await tester.pump(_comeOrGo ~/ 2);
    expect(fadesOver(growing('New')), colors(tester).surfaceContainer);
    await tester.pumpAndSettle();

    await emitRooms(tester, [
      for (final room in _rooms(4))
        if (room['name'] != 'Room 1') room,
    ]);
    await tester.pump();
    await tester.pump(_comeOrGo ~/ 2);
    expect(fadesOver(leaving.first), colors(tester).surfaceContainer);
    await tester.pumpAndSettle();
  });

  testWidgets('a new room grows and fades in, pushing the rooms after it', (
    tester,
  ) async {
    await pumpPage(tester, _rooms(4));
    final before = tops(tester);
    final rowHeight = before['Room 1']! - before['Room 0']!;

    await emitRoom(tester, _room('New', _latest - 500));
    await tester.pump();

    expect(listed(tester), ['Room 0', 'New', 'Room 1', 'Room 2', 'Room 3']);
    expect(tester.getSize(growing('New')).height, 0);
    expect(top(tester, 'Room 1'), before['Room 1']);

    await tester.pump(_comeOrGo ~/ 2);
    final height = tester.getSize(growing('New')).height;
    expect(height, inExclusiveRange(0, rowHeight));
    expect(top(tester, 'Room 1'), before['Room 1']! + height);
    final fade = tester.widget<VeilTransition>(
      find.descendant(
        of: growing('New'),
        matching: find.byType(VeilTransition),
      ),
    );
    expect(fade.shown.value, inExclusiveRange(0, 1));
    expect(fade.color, ground(tester));

    await tester.pump(_comeOrGo ~/ 2);
    await pumpEnd(tester);
    expect(growing('New'), findsNothing);
    expect(top(tester, 'New'), before['Room 1']);
    expect(top(tester, 'Room 1'), before['Room 2']);
    expectStill(tester);
  });

  testWidgets('a room that comes up from below the screen grows in too', (
    tester,
  ) async {
    await pumpPage(tester, _rooms(40));
    expect(tile('Room 30'), findsNothing);
    final before = tops(tester);

    await emitRoom(tester, _room('Room 30', _latest + 1000));
    await tester.pump();

    expect(tester.getSize(growing('Room 30')).height, 0);
    expect(top(tester, 'Room 0'), before['Room 0']);
    await tester.pump(_comeOrGo);
    await pumpEnd(tester);
    expect(top(tester, 'Room 30'), before['Room 0']);
    expect(top(tester, 'Room 0'), before['Room 1']);
    expectStill(tester);
  });

  testWidgets('a room that leaves shrinks and fades out where it was, and '
      'takes no input', (tester) async {
    final rooms = _rooms(4);
    await pumpPage(tester, rooms);
    final before = tops(tester);
    final rowHeight = before['Room 1']! - before['Room 0']!;

    await emitRooms(
      tester,
      rooms.where((room) => room['name'] != 'Room 1').toList(),
    );
    await tester.pump();

    expect(leaving, findsOne);
    expect(find.descendant(of: leaving, matching: tile('Room 1')), findsOne);
    expect(tops(tester), before);
    expect(
      find.descendant(
        of: leaving,
        matching: find.byWidgetPredicate(
          (widget) => widget is IgnorePointer && widget.ignoring,
        ),
      ),
      findsOne,
    );
    expect(
      find.descendant(of: leaving, matching: find.byType(ExcludeSemantics)),
      findsOne,
    );
    expect(
      find.descendant(of: leaving, matching: find.byType(ExcludeFocus)),
      findsOne,
    );

    await tester.pump(_comeOrGo ~/ 2);
    expect(
      top(tester, 'Room 2'),
      inExclusiveRange(before['Room 1']!, before['Room 2']!),
    );
    final fade = tester.widget<VeilTransition>(
      find.descendant(of: leaving, matching: find.byType(VeilTransition)).first,
    );
    expect(fade.shown.value, inExclusiveRange(0, 1));
    expect(fade.color, ground(tester));

    await tester.pump(_comeOrGo ~/ 2);
    await pumpEnd(tester);
    expect(leaving, findsNothing);
    expect(listed(tester), ['Room 0', 'Room 2', 'Room 3']);
    expect(top(tester, 'Room 2'), before['Room 2']! - rowHeight);
    expectStill(tester);
  });

  testWidgets('the last room on screen leaves under the one before it', (
    tester,
  ) async {
    final rooms = _rooms(3);
    await pumpPage(tester, rooms);
    final before = tops(tester);

    await emitRooms(tester, rooms.take(2).toList());
    await tester.pump();

    expect(find.descendant(of: leaving, matching: tile('Room 2')), findsOne);
    expect(tops(tester), before);
    await tester.pump(_comeOrGo);
    await pumpEnd(tester);
    expect(listed(tester), ['Room 0', 'Room 1']);
  });

  testWidgets('the only room leaves the same way, before the list says '
      'that it is empty', (tester) async {
    await pumpPage(tester, _rooms(1));
    final before = tops(tester);

    await emitRooms(tester, []);
    await tester.pump();

    expect(find.descendant(of: leaving, matching: tile('Room 0')), findsOne);
    expect(tops(tester), before);
    expect(find.text('No chats yet'), findsNothing);
    expect(roomAt(tester, tester.getCenter(tile('Room 0'))), isNull);

    await tester.pump(_comeOrGo ~/ 2);
    final fade = tester.widget<VeilTransition>(
      find.descendant(of: leaving, matching: find.byType(VeilTransition)).first,
    );
    expect(fade.shown.value, inExclusiveRange(0, 1));
    expect(fade.color, ground(tester));
    expect(tester.getSize(leaving).height, greaterThan(0));
    expect(find.text('No chats yet'), findsNothing);

    await tester.pump(_comeOrGo ~/ 2);
    await pumpEnd(tester);
    expect(leaving, findsNothing);
    expect(tile('Room 0'), findsNothing);
    expect(find.text('No chats yet'), findsOne);
    await tester.pumpAndSettle();
    expectStill(tester);
  });

  testWidgets('the last room a filter shows leaves the same way', (
    tester,
  ) async {
    await pumpPage(tester, [
      {..._room('Room 0', _latest), 'unreadCount': 1},
      _room('Room 1', _latest - 1000),
    ]);
    await tester.tap(find.byKey(const ValueKey(RoomListFilter.unread)));
    await tester.pumpAndSettle();
    expect(listed(tester), ['Room 0']);
    final before = tops(tester);

    await emitRoom(tester, _room('Room 0', _latest));
    await tester.pump();

    expect(find.descendant(of: leaving, matching: tile('Room 0')), findsOne);
    expect(tops(tester), before);
    expect(find.text('No unread chats'), findsNothing);

    await tester.pump(_comeOrGo ~/ 2);
    expect(leaving, findsOne);
    expect(find.text('No unread chats'), findsNothing);

    await tester.pump(_comeOrGo ~/ 2);
    await pumpEnd(tester);
    expect(leaving, findsNothing);
    expect(tile('Room 0'), findsNothing);
    expect(find.text('No unread chats'), findsOne);
  });

  testWidgets('a room that arrives while the only one leaves ends its '
      'leaving', (tester) async {
    await pumpPage(tester, _rooms(1));
    await emitRooms(tester, []);
    await tester.pump();
    await tester.pump(_comeOrGo ~/ 2);
    expect(leaving, findsOne);

    await emitRooms(tester, [_room('New', _latest)]);
    await tester.pump();

    expect(leaving, findsNothing);
    expect(growing('New'), findsOne);
    await tester.pumpAndSettle();
    expect(listed(tester), ['New']);

    // The room that left first does not show again with the next to leave.
    await emitRooms(tester, []);
    await tester.pump();
    expect(leaving, findsOne);
    expect(find.descendant(of: leaving, matching: tile('New')), findsOne);
  });

  testWidgets('the first room of an empty list grows and fades in', (
    tester,
  ) async {
    await pumpPage(tester, []);
    expect(find.text('No chats yet'), findsOne);

    await emitRoom(tester, _room('New', _latest));
    await tester.pump();

    expect(find.text('No chats yet'), findsNothing);
    expect(growing('New'), findsOne);
    expect(tester.getSize(growing('New')).height, 0);
    await tester.pump(_comeOrGo ~/ 2);
    final fade = tester.widget<VeilTransition>(
      find.descendant(
        of: growing('New'),
        matching: find.byType(VeilTransition),
      ),
    );
    expect(fade.shown.value, inExclusiveRange(0, 1));
    final midWay = tester.getSize(growing('New')).height;
    expect(midWay, greaterThan(0));

    await tester.pump(_comeOrGo ~/ 2);
    expect(tester.getSize(growing('New')).height, greaterThan(midWay));
    await pumpEnd(tester);
    expect(find.byType(SizeTransition), findsNothing);
    expect(listed(tester), ['New']);
    expectStill(tester);
  });

  testWidgets('the first room a filter finds comes in the same way', (
    tester,
  ) async {
    await pumpPage(tester, _rooms(2));
    await tester.tap(find.byKey(const ValueKey(RoomListFilter.unread)));
    await tester.pumpAndSettle();
    expect(find.text('No unread chats'), findsOne);

    await emitRoom(tester, {
      ..._room('Room 1', _latest - 1000),
      'unreadCount': 1,
    });
    await tester.pump();

    expect(find.text('No unread chats'), findsNothing);
    expect(growing('Room 1'), findsOne);
    expect(tester.getSize(growing('Room 1')).height, 0);
    await tester.pump(_comeOrGo);
    await pumpEnd(tester);
    expect(listed(tester), ['Room 1']);
  });

  testWidgets('a room that comes back while leaving is listed only once', (
    tester,
  ) async {
    final rooms = _rooms(3);
    await pumpPage(tester, rooms);

    await emitRooms(
      tester,
      rooms.where((room) => room['name'] != 'Room 1').toList(),
    );
    await tester.pump();
    await tester.pump(_comeOrGo ~/ 2);
    await emitRooms(tester, rooms);
    await tester.pump();

    expect(leaving, findsNothing);
    expect(listed(tester), ['Room 0', 'Room 1', 'Room 2']);
    await tester.pumpAndSettle();
    expect(listed(tester), ['Room 0', 'Room 1', 'Room 2']);
  });

  testWidgets('favourites, which their list builds anew when they move, '
      'slide as well', (tester) async {
    await pumpPage(tester, [
      _room('Alpha', _latest, isPinned: true, order: 0.2),
      _room('Beta', _latest, isPinned: true, order: 0.4),
      _room('Gamma', _latest, isPinned: true, order: 0.6),
      _room('Other', _latest),
    ]);
    final before = tops(tester);

    await emitRoom(tester, _room('Gamma', _latest, isPinned: true, order: 0.1));
    await pumpChange(tester);

    expect(listed(tester), ['Gamma', 'Alpha', 'Beta', 'Other']);
    expect(tops(tester), before);
    await tester.pump(_shift ~/ 2);
    expect(
      top(tester, 'Gamma'),
      inExclusiveRange(before['Alpha']!, before['Gamma']!),
    );
    await tester.pump(_shift ~/ 2);
    expect(top(tester, 'Gamma'), before['Alpha']);
    expect(top(tester, 'Alpha'), before['Beta']);
    expect(top(tester, 'Other'), before['Other']);
  });

  group('applies at once', () {
    /// One frame shows [after] in its final place, with nothing left to run.
    Future<void> expectJump(
      WidgetTester tester, {
      required List<String> after,
    }) async {
      await tester.pump();
      expect(listed(tester).take(after.length), after);
      expect(leaving, findsNothing);
      expect(find.byType(SizeTransition), findsNothing);
      final shown = tops(tester);
      await tester.pump();
      await tester.pump(_shift);
      expect(tops(tester), shown);
    }

    testWidgets('under reduced motion', (tester) async {
      final rooms = _rooms(5);
      await pumpPage(tester, rooms, reducedMotion: true);
      final before = tops(tester);

      await emitRoom(tester, _room('Room 3', _latest + 1000));
      await expectJump(
        tester,
        after: ['Room 3', 'Room 0', 'Room 1', 'Room 2', 'Room 4'],
      );
      expect(top(tester, 'Room 3'), before['Room 0']);
      expectStill(tester);

      await emitRoom(tester, _room('New', _latest + 2000));
      await expectJump(tester, after: ['New', 'Room 3', 'Room 0']);
      expect(top(tester, 'New'), before['Room 0']);
      expectStill(tester);

      await emitRooms(tester, [
        for (final room in rooms)
          if (room['name'] != 'Room 0') room,
      ]);
      await expectJump(tester, after: ['Room 1', 'Room 2', 'Room 3', 'Room 4']);
      expect(top(tester, 'Room 1'), before['Room 0']);
      expectStill(tester);
    });

    testWidgets('when many rooms change together', (tester) async {
      final rooms = _rooms(8);
      await pumpPage(tester, rooms);
      const changed = RoomRowMotion.maxChangedRows + 1;

      // The rooms from the end come first, a new one in between, and one of
      // those on screen leaves.
      await emitRooms(tester, [
        for (final (index, room) in rooms.indexed)
          if (index >= rooms.length - (changed - 2))
            _room(room['name']! as String, _latest + 1000 + index)
          else if (index > 0)
            room,
        _room('New', _latest - 1500),
      ]);
      await expectJump(tester, after: ['Room 7', 'Room 6', 'Room 5', 'Room 1']);
      expect(listed(tester), contains('New'));
      expect(listed(tester), isNot(contains('Room 0')));
      expectStill(tester);
    });

    testWidgets('as the search narrows the list with every letter', (
      tester,
    ) async {
      await pumpPage(tester, [
        _room('Apple', _latest),
        _room('Banana', _latest - 1000),
        _room('Avocado', _latest - 2000),
      ]);
      final before = tops(tester);

      await tester.enterText(find.byType(TextField), 'a');
      await tester.pump(const Duration(milliseconds: 250));
      expect(listed(tester), ['Apple', 'Banana', 'Avocado']);
      // The way to search the messages grows in above the rows once.
      await tester.pump(Durations.short4);
      final searching = tops(tester);

      await tester.enterText(find.byType(TextField), 'av');
      await tester.pump(const Duration(milliseconds: 250));
      await expectJump(tester, after: ['Avocado']);
      expect(top(tester, 'Avocado'), searching['Apple']);

      await tester.enterText(find.byType(TextField), '');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(Durations.short3);
      await expectJump(tester, after: ['Apple', 'Banana', 'Avocado']);
      expect(tops(tester), before);
    });

    testWidgets('to rows still moving when the search changes without '
        'changing what it finds', (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpPage(tester, _rooms(5));
      await tester.enterText(find.byType(TextField), 'roo');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      final before = tops(tester);

      await tester.enterText(find.byType(TextField), 'room');
      await tester.pump(const Duration(milliseconds: 100));
      await emitRoom(tester, _room('Room 3', _latest + 1000));
      await pumpChange(tester);
      await tester.pump(const Duration(milliseconds: 140));
      expect(
        top(tester, 'Room 3'),
        inExclusiveRange(before['Room 0']!, before['Room 3']!),
        reason: 'the search has not changed yet',
      );

      // The search takes the new query, which finds the same rooms.
      await tester.pump(const Duration(milliseconds: 10));

      expect(listed(tester), [
        'Room 3',
        'Room 0',
        'Room 1',
        'Room 2',
        'Room 4',
      ]);
      expect(top(tester, 'Room 3'), before['Room 0']);
      expect(top(tester, 'Room 0'), before['Room 1']);
      expect(top(tester, 'Room 2'), before['Room 3']);
      expectSemanticsWhereRowsShow(tester);
      await tester.pump();
      expectStill(tester);
      semantics.dispose();
    });

    testWidgets('when the search leaves no room', (tester) async {
      await pumpPage(tester, _rooms(1));

      await tester.enterText(find.byType(TextField), 'x');
      await tester.pump(const Duration(milliseconds: 250));

      expect(leaving, findsNothing);
      expect(tile('Room 0'), findsNothing);
      await tester.pump();
      await tester.pump(_comeOrGo);
      expect(leaving, findsNothing);
    });

    testWidgets('when the only room goes under reduced motion', (tester) async {
      await pumpPage(tester, _rooms(1), reducedMotion: true);

      await emitRooms(tester, []);
      await tester.pump();

      expect(leaving, findsNothing);
      expect(tile('Room 0'), findsNothing);
      expect(find.text('No chats yet'), findsOne);
    });

    testWidgets('to the only room, still leaving when the app goes out of '
        'sight and shows again', (tester) async {
      await pumpPage(tester, _rooms(1));
      await emitRooms(tester, []);
      await tester.pump();
      await tester.pump(_comeOrGo ~/ 2);
      expect(leaving, findsOne);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      expect(leaving, findsNothing);
      expect(find.text('No chats yet'), findsOne);
    });

    testWidgets('to rows still moving when the app goes out of sight and '
        'shows again', (tester) async {
      await pumpPage(tester, _rooms(5));
      final before = tops(tester);
      await emitRoom(tester, _room('Room 3', _latest + 1000));
      await pumpChange(tester);
      await tester.pump(_shift ~/ 2);
      expect(
        top(tester, 'Room 3'),
        inExclusiveRange(before['Room 0']!, before['Room 3']!),
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      expect(top(tester, 'Room 3'), before['Room 0']);
      expect(top(tester, 'Room 0'), before['Room 1']);
      expect(top(tester, 'Room 2'), before['Room 3']);
      await tester.pump();
      expectStill(tester);
    });

    testWidgets('when the first room comes under reduced motion', (
      tester,
    ) async {
      await pumpPage(tester, [], reducedMotion: true);

      await emitRoom(tester, _room('New', _latest));
      await expectJump(tester, after: ['New']);
      expectStill(tester);
    });

    testWidgets('when the first rooms come to a list that was loading', (
      tester,
    ) async {
      await pumpPage(tester, null);
      expect(find.byType(RoomTile), findsNothing);
      expect(find.text('No chats yet'), findsNothing);

      await emitRooms(tester, _rooms(2));
      await expectJump(tester, after: ['Room 0', 'Room 1']);
      await tester.pumpAndSettle();
      expectStill(tester);
    });

    testWidgets('for rows that scrolling brings in, also right after a '
        'change that did not reach the screen', (tester) async {
      await pumpPage(tester, _rooms(40));
      expect(tile('Room 20'), findsNothing);

      // Too far down to be built, in the old place and in the new one.
      await emitRoom(tester, _room('Room 30', _latest - 19500));
      await tester.pumpAndSettle();
      expect(tile('Room 30'), findsNothing);

      await tester.drag(find.byType(CustomScrollView), const Offset(0, -900));
      await tester.pump();

      expect(tile('Room 30'), findsOne);
      expect(find.byType(SizeTransition), findsNothing);
      final shown = tops(tester);
      await tester.pump(_shift);
      expect(tops(tester), shown);
    });

    testWidgets('when the app shows again after the rooms changed unseen', (
      tester,
    ) async {
      await pumpPage(tester, _rooms(5));
      final before = tops(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await emitRoom(tester, _room('Room 3', _latest + 1000));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await expectJump(
        tester,
        after: ['Room 3', 'Room 0', 'Room 1', 'Room 2', 'Room 4'],
      );
      expect(top(tester, 'Room 3'), before['Room 0']);

      // What changes in sight moves again.
      await emitRoom(tester, _room('Room 4', _latest + 2000));
      await pumpChange(tester);
      expect(top(tester, 'Room 4'), before['Room 4']);
      await tester.pump(_shift);
      expect(top(tester, 'Room 4'), before['Room 0']);
    });

    testWidgets('for a list that was not there when the rooms changed', (
      tester,
    ) async {
      await pumpPage(tester, _rooms(5));
      final before = tops(tester);
      await tester.tap(find.text('Spaces'));
      await tester.pumpAndSettle();

      await emitRoom(tester, _room('Room 3', _latest + 1000));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Chats'));
      await tester.pump();

      expect(top(tester, 'Room 3'), before['Room 0']);
      expect(top(tester, 'Room 0'), before['Room 1']);
    });
  });
}
