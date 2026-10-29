import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

void main() {
  Future<void> pumpTile(WidgetTester tester, RoomSummary room) {
    return tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RoomTile(room: room, onPinToggle: () {}, onTap: () {}),
        ),
      ),
    );
  }

  for (final isInvited in [false, true]) {
    testWidgets('ink uses the rounded tile shape (invited: $isInvited)', (
      tester,
    ) async {
      await pumpTile(
        tester,
        RoomSummary(id: '!r:localhost', name: 'Room', isInvited: isInvited),
      );

      final inkWell = tester.widget<InkWell>(find.byType(InkWell).first);
      expect(inkWell.customBorder, roomTileShape);
      final inkMaterial = tester.widget<Material>(
        find
            .ancestor(
              of: find.byWidget(inkWell),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(inkMaterial.shape, roomTileShape);
      expect(inkMaterial.clipBehavior, Clip.antiAlias);
    });
  }
}
