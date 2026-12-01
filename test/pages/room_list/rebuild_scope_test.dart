import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_header.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/room_list/detail_pane_navigator.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/app_harness.dart';
import '../../support/builders.dart';
import '../../support/fake_native.dart';
import '../../support/rebuild_counter.dart';

Map<String, Object?> _room(int index, {int unreadCount = 0, int? at}) =>
    roomJson(
      id: '!r$index:localhost',
      name: 'Room $index',
      unreadCount: unreadCount,
      lastMessage: lastMessageJson(timestampMillis: at ?? 1000 - index),
    );

/// Counts what one event of the room list builds again: the rows it is
/// about and what counts the rooms, not the page or the chat open beside
/// the list.
void main() {
  late FakeNative native;
  setUp(
    () => MeteorNative.instanceForTesting = native = FakeNative(
      rooms: [for (var index = 0; index < 20; index++) _room(index)],
      responses: {...chatRoomResponses, 'space_list': <Object>[]},
    ),
  );
  tearDown(() => MeteorNative.instanceForTesting = null);

  Finder tile(String name) => find.widgetWithText(RoomTile, name);

  /// The list beside the open chat of room 0, past the first event of the
  /// list, which always tells of every room.
  Future<RebuildCounter> pumpWithOpenRoom(WidgetTester tester) async {
    final rebuilds = RebuildCounter();
    await pumpRoomList(
      tester,
      viewSize: const Size(1200, 800),
      timelineFactory: emptyTimelines,
    );
    await tester.pumpAndSettle();
    await tester.tap(tile('Room 0'));
    await tester.pumpAndSettle();
    native.emitRoom(_room(19, unreadCount: 1));
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsOneWidget);
    rebuilds.reset();
    return rebuilds;
  }

  testWidgets('what another room that reads differently builds again', (
    tester,
  ) async {
    final rebuilds = await pumpWithOpenRoom(tester);

    native.emitRoom(_room(5, unreadCount: 1));
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: tile('Room 5'), matching: find.text('1')),
      findsOneWidget,
    );
    expect(rebuilds.of<RoomListPage>(), 0, reason: '${rebuilds.all}');
    expect(rebuilds.of<RoomTile>(), 1);
    expect(rebuilds.of<RoomListFilterBar>(), 1);
    expect(rebuilds.of<DetailPaneNavigator>(), 0);
    expect(rebuilds.of<ChatRoomPage>(), 0);
    expect(rebuilds.of<ChatHeader>(), 0);
    expect(rebuilds.of<MessageList>(), 0);
    expect(rebuilds.of<ComposeBar>(), 0);
  });

  testWidgets('what a room that moves in the list builds again', (
    tester,
  ) async {
    final rebuilds = await pumpWithOpenRoom(tester);

    native.emitRoom(_room(5, at: 5000));
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(tile('Room 5')).dy,
      lessThan(tester.getTopLeft(tile('Room 0')).dy),
    );
    expect(rebuilds.of<RoomListPage>(), 0, reason: '${rebuilds.all}');
    expect(rebuilds.of<RoomTile>(), 1);
    expect(rebuilds.of<ChatRoomPage>(), 0);
    expect(rebuilds.of<MessageList>(), 0);
    expect(rebuilds.of<ComposeBar>(), 0);
  });

  testWidgets('a whole list in which another room reads differently builds '
      'the open chat no more than that room alone', (tester) async {
    final rebuilds = await pumpWithOpenRoom(tester);

    native.emitRooms([
      for (var index = 0; index < 20; index++)
        _room(index, unreadCount: index == 5 || index == 19 ? 1 : 0),
    ], wholeList: true);
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: tile('Room 5'), matching: find.text('1')),
      findsOneWidget,
    );
    expect(rebuilds.of<RoomListPage>(), 0, reason: '${rebuilds.all}');
    expect(rebuilds.of<RoomTile>(), 1);
    expect(rebuilds.of<ChatRoomPage>(), 0);
  });

  testWidgets('the open room reading differently builds its chat again '
      'with what changed', (tester) async {
    final rebuilds = await pumpWithOpenRoom(tester);

    native.emitRoom(
      roomJson(
        id: '!r0:localhost',
        name: 'Renamed',
        lastMessage: lastMessageJson(timestampMillis: 1000),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ChatHeader, 'Renamed'), findsOneWidget);
    expect(rebuilds.of<ChatRoomPage>(), greaterThan(0));
  });
}
