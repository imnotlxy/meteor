import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_switcher.dart';

const _general = RoomSummary(
  id: '!general:localhost',
  name: 'General',
  aliases: ['#general:localhost'],
);
const _design = RoomSummary(
  id: '!design:localhost',
  name: 'Design reviews',
  aliases: ['#ux:localhost'],
);
const _bobDm = RoomSummary(
  id: '!bob:localhost',
  name: 'Bob',
  isDirect: true,
  directUserId: '@bob:localhost',
);
const _project = RoomSummary(
  id: '!project:localhost',
  name: 'Project Meteor',
  heroNames: ['Alice Liddell', 'Bob'],
);
const _space = RoomSummary(
  id: '!space:localhost',
  name: 'General space',
  isSpace: true,
);
const _invite = RoomSummary(
  id: '!invite:localhost',
  name: 'General invite',
  isInvited: true,
);
const _rooms = [_general, _design, _bobDm, _project, _space, _invite];

List<String> _ids(List<RoomSummary> rooms) => [
  for (final room in rooms) room.id,
];

void main() {
  group('rankSwitcherRooms', () {
    test('without a query lists recent rooms first, then the list order', () {
      final ranked = rankSwitcherRooms(
        _rooms,
        '',
        recentRoomIds: [_project.id, _general.id, _bobDm.id],
        currentRoomId: _general.id,
      );

      expect(_ids(ranked), [_project.id, _bobDm.id, _design.id]);
    });

    test('leaves out invites, with or without a query', () {
      expect(_ids(rankSwitcherRooms(_rooms, '')), isNot(contains(_invite.id)));
      expect(_ids(rankSwitcherRooms(_rooms, 'general')), [_general.id]);
    });

    test('matches names, aliases, member names and user IDs', () {
      expect(_ids(rankSwitcherRooms(_rooms, 'ux')), [_design.id]);
      expect(_ids(rankSwitcherRooms(_rooms, 'liddell')), [_project.id]);
      expect(_ids(rankSwitcherRooms(_rooms, '@bob')), [_bobDm.id]);
      expect(_ids(rankSwitcherRooms(_rooms, 'REVIEWS')), [_design.id]);
    });

    test('ranks a room named after the query above one with that member', () {
      expect(_ids(rankSwitcherRooms(_rooms, 'bob')), [_bobDm.id, _project.id]);
    });

    test('matches letters in order as a last resort', () {
      expect(_ids(rankSwitcherRooms(_rooms, 'pmtr')), [_project.id]);
      expect(rankSwitcherRooms(_rooms, 'zzz'), isEmpty);
    });

    test('never offers spaces or the current room', () {
      final ranked = rankSwitcherRooms(
        _rooms,
        'general',
        currentRoomId: _general.id,
      );
      expect(ranked, isEmpty);
    });

    test('breaks ties by recency', () {
      final ranked = rankSwitcherRooms(
        _rooms,
        'e',
        recentRoomIds: [_project.id],
      );
      expect(ranked.first.id, _project.id);
    });
  });

  group('RoomSwitcherDialog', () {
    Future<List<RoomSummary?>> pumpSwitcher(
      WidgetTester tester, {
      List<RoomSummary> rooms = _rooms,
    }) async {
      final results = <RoomSummary?>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => results.add(
                await showRoomSwitcher(
                  context,
                  rooms: rooms,
                  recentRoomIds: const [],
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return results;
    }

    testWidgets('filters as you type and opens the first match on Enter', (
      tester,
    ) async {
      final results = await pumpSwitcher(tester);

      await tester.enterText(find.byType(TextField), 'design');
      await tester.pump();
      expect(find.text('Design reviews'), findsOneWidget);
      expect(find.text('General'), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(results, [_design]);
    });

    testWidgets('arrow keys move the selection and wrap around', (
      tester,
    ) async {
      final results = await pumpSwitcher(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      final highlighted = tester.widget<ListTile>(
        find.ancestor(
          of: find.text('Design reviews'),
          matching: find.byType(ListTile),
        ),
      );
      expect(highlighted.selected, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(results, [_project]);
    });

    testWidgets('Esc closes without picking a room', (tester) async {
      final results = await pumpSwitcher(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(find.byType(RoomSwitcherDialog), findsNothing);
      expect(results, [null]);
    });

    testWidgets('Enter picks an IME candidate instead of a room', (
      tester,
    ) async {
      final results = await pumpSwitcher(tester);
      final field = tester.widget<TextField>(find.byType(TextField));
      field.controller!.value = const TextEditingValue(
        text: 'sheji',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      );
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(find.byType(RoomSwitcherDialog), findsOneWidget);
      expect(results, isEmpty);
    });

    Future<void> refineAfterScrolling(
      WidgetTester tester, {
      required bool throughNoResults,
    }) async {
      final manyRooms = [
        for (var i = 0; i < 30; i++)
          RoomSummary(id: '!room$i:localhost', name: 'Room $i'),
      ];
      final results = await pumpSwitcher(tester, rooms: manyRooms);

      await tester.enterText(find.byType(TextField), 'room');
      await tester.pump();
      for (var i = 0; i < 29; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      }
      await tester.pumpAndSettle();
      final scrollable = find.descendant(
        of: find.byType(RoomSwitcherDialog),
        matching: find.byType(SingleChildScrollView),
      );
      expect(
        tester.widget<SingleChildScrollView>(scrollable).controller!.offset,
        greaterThan(0),
      );

      if (throughNoResults) {
        await tester.enterText(find.byType(TextField), 'room zzz');
        await tester.pumpAndSettle();
        expect(find.byType(ListTile), findsNothing);
      }
      await tester.enterText(find.byType(TextField), 'room 1');
      await tester.pumpAndSettle();

      final first = find.ancestor(
        of: find.text('Room 1'),
        matching: find.byType(ListTile),
      );
      expect(tester.widget<ListTile>(first).selected, isTrue);
      final viewport = tester.getRect(scrollable);
      final tile = tester.getRect(first);
      expect(tile.top, greaterThanOrEqualTo(viewport.top));
      expect(tile.bottom, lessThanOrEqualTo(viewport.bottom));

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(results.single?.name, 'Room 1');
    }

    testWidgets(
      'refining the query after scrolling shows the new first match',
      (tester) => refineAfterScrolling(tester, throughNoResults: false),
    );

    testWidgets(
      'results returning after an empty query start at the top',
      (tester) => refineAfterScrolling(tester, throughNoResults: true),
    );
    Future<void> mouseScrollThenMove(
      WidgetTester tester, {
      required String highlightedBefore,
      required bool scrollToEnd,
      required LogicalKeyboardKey key,
      required String expected,
    }) async {
      final manyRooms = [
        for (var i = 0; i < 30; i++)
          RoomSummary(id: '!room$i:localhost', name: 'Room $i'),
      ];
      final results = await pumpSwitcher(tester, rooms: manyRooms);
      await tester.enterText(find.byType(TextField), 'room');
      await tester.pumpAndSettle();
      if (highlightedBefore == 'Room 29') {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
      }
      Finder tileOf(String name) =>
          find.ancestor(of: find.text(name), matching: find.byType(ListTile));
      expect(
        tester.widget<ListTile>(tileOf(highlightedBefore)).selected,
        isTrue,
      );

      final scrollable = find.descendant(
        of: find.byType(RoomSwitcherDialog),
        matching: find.byType(SingleChildScrollView),
      );
      final controller = tester
          .widget<SingleChildScrollView>(scrollable)
          .controller!;
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(
        mouse.hover(tester.getCenter(scrollable)),
      );
      await tester.sendEventToBinding(
        mouse.scroll(Offset(0, scrollToEnd ? 100000 : -100000)),
      );
      await tester.pumpAndSettle();
      expect(
        controller.offset,
        scrollToEnd
            ? controller.position.maxScrollExtent
            : controller.position.minScrollExtent,
      );

      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();

      expect(tester.widget<ListTile>(tileOf(expected)).selected, isTrue);
      final viewport = tester.getRect(scrollable);
      final tile = tester.getRect(tileOf(expected));
      expect(tile.top, greaterThanOrEqualTo(viewport.top));
      expect(tile.bottom, lessThanOrEqualTo(viewport.bottom));

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(results.single?.name, expected);
    }

    testWidgets(
      '↓ after scrolling the mouse past the highlight scrolls back up to it',
      (tester) => mouseScrollThenMove(
        tester,
        highlightedBefore: 'Room 0',
        scrollToEnd: true,
        key: LogicalKeyboardKey.arrowDown,
        expected: 'Room 1',
      ),
    );

    testWidgets(
      '↑ after scrolling the mouse past the highlight scrolls back down to it',
      (tester) => mouseScrollThenMove(
        tester,
        highlightedBefore: 'Room 29',
        scrollToEnd: false,
        key: LogicalKeyboardKey.arrowUp,
        expected: 'Room 28',
      ),
    );

    testWidgets(
      '↓ from the last room at the bottom wraps around to the first',
      (tester) => mouseScrollThenMove(
        tester,
        highlightedBefore: 'Room 29',
        scrollToEnd: true,
        key: LogicalKeyboardKey.arrowDown,
        expected: 'Room 0',
      ),
    );

    testWidgets(
      '↑ from the first room at the top wraps around to the last',
      (tester) => mouseScrollThenMove(
        tester,
        highlightedBefore: 'Room 0',
        scrollToEnd: false,
        key: LogicalKeyboardKey.arrowUp,
        expected: 'Room 29',
      ),
    );
  });
}
