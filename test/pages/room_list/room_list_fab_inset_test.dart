import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/fab_clearance.dart';

import '../../support/fake_native.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

const _roomCount = 30;

Map<String, Object?> _room(int index) =>
    roomJson(id: '!room$index:localhost', name: 'Room $index');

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
    await pumpRoomList(tester, locale: const Locale('en'));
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

  testWidgets('wide layout has no button over the rooms', (tester) async {
    await pumpPage(tester, size: const Size(1200, 800), bottomInset: 40);
    expect(find.byType(FloatingActionButton), findsNothing);
    final lastTileRect = await scrollToLastRoom(tester);
    expect(lastTileRect.bottom, lessThanOrEqualTo(800 - 40));
  });
}
