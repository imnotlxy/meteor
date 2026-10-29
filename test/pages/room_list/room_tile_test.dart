import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

void main() {
  Future<void> pumpTile(WidgetTester tester, RoomSummary room) {
    return tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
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

  group('formatRoomListTimestamp', () {
    final today = DateTime(2026, 10, 29);
    final en = lookupAppLocalizations(const Locale('en'));
    final zh = lookupAppLocalizations(
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    test('formats relative to today in English', () {
      expect(
        formatRoomListTimestamp(DateTime(2026, 10, 29, 9, 5), today, en),
        '09:05',
      );
      expect(
        formatRoomListTimestamp(DateTime(2026, 10, 28), today, en),
        'Yesterday',
      );
      expect(formatRoomListTimestamp(DateTime(2026, 10, 26), today, en), 'Mon');
      expect(formatRoomListTimestamp(DateTime(2026, 3, 7), today, en), '3/7');
      expect(
        formatRoomListTimestamp(DateTime(2025, 3, 7), today, en),
        '3/7/2025',
      );
    });

    test('formats relative to today in Chinese', () {
      expect(formatRoomListTimestamp(DateTime(2026, 10, 28), today, zh), '昨天');
      expect(formatRoomListTimestamp(DateTime(2026, 10, 26), today, zh), '周一');
      expect(
        formatRoomListTimestamp(DateTime(2025, 3, 7), today, zh),
        '2025/3/7',
      );
    });
  });
}
