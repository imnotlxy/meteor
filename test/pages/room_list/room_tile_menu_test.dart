import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

const _room = RoomSummary(
  id: '!room:localhost',
  name: 'Room',
  activeMembersCount: 2,
);

/// Locks in what the room tile's context menu offers, in which order, and
/// which action each entry runs.
void main() {
  final chosen = <String>[];

  setUp(chosen.clear);

  Future<void> pumpTile(WidgetTester tester, Widget tile) => tester.pumpWidget(
    MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: appSupportedLocales,
      home: Scaffold(body: tile),
    ),
  );

  RoomTile tile({
    RoomSummary room = _room,
    bool isPinActionPending = false,
    bool isDirectActionPending = false,
    bool isMuteActionPending = false,
    bool isMarkUnreadActionPending = false,
    bool isLeaveRoomPending = false,
  }) => RoomTile(
    room: room,
    onPinToggle: () => chosen.add('pin'),
    onEditFolders: () => chosen.add('folders'),
    onDirectToggle: () => chosen.add('direct'),
    onMuteToggle: () => chosen.add('mute'),
    onMarkUnreadToggle: () => chosen.add('unread'),
    onReportRoom: () => chosen.add('report'),
    onLeaveRoom: () => chosen.add('leave'),
    isPinActionPending: isPinActionPending,
    isDirectActionPending: isDirectActionPending,
    isMuteActionPending: isMuteActionPending,
    isMarkUnreadActionPending: isMarkUnreadActionPending,
    isLeaveRoomPending: isLeaveRoomPending,
  );

  Future<void> openMenu(WidgetTester tester) async {
    await tester.longPress(find.text('Room'));
    await tester.pumpAndSettle();
  }

  List<String> entries(WidgetTester tester) {
    final labels = find.descendant(
      of: find.byWidgetPredicate((widget) => widget is PopupMenuItem),
      matching: find.byType(Text),
    );
    return [for (final text in tester.widgetList<Text>(labels)) text.data!];
  }

  PopupMenuItem<Object?> entry(WidgetTester tester, String label) =>
      tester.widget(
        find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((widget) => widget is PopupMenuItem),
        ),
      );

  testWidgets('offers everything in its order, the risky part set apart', (
    tester,
  ) async {
    await pumpTile(tester, tile());

    await openMenu(tester);

    expect(entries(tester), [
      'Pin',
      'Add to folder',
      'Mark as DM',
      'Mute',
      'Mark as unread',
      'Report room',
      'Leave room',
    ]);
    expect(find.byType(PopupMenuDivider), findsOneWidget);
    final divider = tester.getTopLeft(find.byType(PopupMenuDivider)).dy;
    expect(
      tester.getTopLeft(find.text('Mark as unread')).dy,
      lessThan(divider),
    );
    expect(
      tester.getTopLeft(find.text('Report room')).dy,
      greaterThan(divider),
    );
  });

  for (final (label, action) in [
    ('Pin', 'pin'),
    ('Add to folder', 'folders'),
    ('Mark as DM', 'direct'),
    ('Mute', 'mute'),
    ('Mark as unread', 'unread'),
    ('Report room', 'report'),
    ('Leave room', 'leave'),
  ]) {
    testWidgets('"$label" runs its action alone', (tester) async {
      await pumpTile(tester, tile());
      await openMenu(tester);

      await tester.tap(find.text(label));
      await tester.pumpAndSettle();

      expect(chosen, [action]);
    });
  }

  testWidgets('dismissing it runs nothing', (tester) async {
    await pumpTile(tester, tile());
    await openMenu(tester);

    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();

    expect(chosen, isEmpty);
  });

  testWidgets('labels and icons follow the state of the room', (tester) async {
    await pumpTile(
      tester,
      tile(
        room: const RoomSummary(
          id: '!room:localhost',
          name: 'Room',
          isPinned: true,
          isDirect: true,
          isMarkedUnread: true,
          notificationMode: RoomNotificationMode.mentionsOnly,
          folders: ['Work'],
        ),
      ),
    );

    await openMenu(tester);

    expect(entries(tester), [
      'Unpin',
      'Change folders',
      'Unmark as DM',
      'Unmute',
      'Remove unread mark',
      'Report room',
      'Leave room',
    ]);
    for (final icon in [
      Icons.push_pin,
      Icons.person_remove_outlined,
      Icons.notifications_active_outlined,
      Icons.mark_chat_read_outlined,
    ]) {
      expect(find.byIcon(icon), findsWidgets);
    }
  });

  testWidgets('pending actions show so and cannot be chosen again', (
    tester,
  ) async {
    await pumpTile(
      tester,
      tile(
        isPinActionPending: true,
        isDirectActionPending: true,
        isMuteActionPending: true,
        isMarkUnreadActionPending: true,
        isLeaveRoomPending: true,
      ),
    );

    await openMenu(tester);

    expect(entries(tester), [
      'Pinning…',
      'Add to folder',
      'Marking as DM…',
      'Mute',
      'Mark as unread',
      'Report room',
      'Leaving room…',
    ]);
    for (final label in [
      'Pinning…',
      'Marking as DM…',
      'Mute',
      'Mark as unread',
      'Leaving room…',
    ]) {
      expect(entry(tester, label).enabled, isFalse, reason: label);
    }
    expect(entry(tester, 'Add to folder').enabled, isTrue);
    expect(entry(tester, 'Report room').enabled, isTrue);
  });

  testWidgets('actions without a handler or use are left out', (tester) async {
    await pumpTile(
      tester,
      RoomTile(
        room: const RoomSummary(
          id: '!room:localhost',
          name: 'Room',
          unreadCount: 3,
        ),
        onPinToggle: () {},
        onDirectToggle: () {},
        onMarkUnreadToggle: () {},
      ),
    );

    await openMenu(tester);

    expect(entries(tester), ['Pin']);
    expect(find.byType(PopupMenuDivider), findsNothing);
  });

  testWidgets('either of report and leave brings the divider', (tester) async {
    await pumpTile(
      tester,
      RoomTile(room: _room, onPinToggle: () {}, onLeaveRoom: () {}),
    );

    await openMenu(tester);

    expect(find.byType(PopupMenuDivider), findsOneWidget);
  });
}
