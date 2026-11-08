import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';
import 'package:meteor/pages/room_link_sheet.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';

void main() {
  late Map<String, Completer<DiscoverRoomEntry?>> lookups;
  late Map<String, Completer<String>> joins;

  Future<DiscoverRoomEntry?> lookup(
    String query, {
    List<String> via = const [],
  }) => (lookups[query] = Completer()).future;

  Future<String> join(String roomIdOrAlias, {List<String> via = const []}) =>
      (joins[roomIdOrAlias] = Completer()).future;

  setUp(() {
    lookups = {};
    joins = {};
  });

  Future<BuildContext> pumpApp(WidgetTester tester) async {
    late BuildContext appContext;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Builder(
          builder: (context) {
            appContext = context;
            return const Scaffold();
          },
        ),
      ),
    );
    return appContext;
  }

  Future<DiscoverRoomEntry?> showSheet(
    BuildContext context,
    String alias, {
    Stream<OwnMembershipChange> memberships = const Stream.empty(),
  }) => showRoomLinkSheet(
    context,
    MatrixRoomLink(alias),
    lookup: lookup,
    join: join,
    ownKnocks: () => OwnKnocks(changes: memberships),
  );

  /// The sheets spin while busy, so they never settle.
  Future<void> finishAnimations(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> dismissAndShowNext(
    WidgetTester tester,
    BuildContext context,
  ) async {
    Navigator.of(context).pop();
    await tester.pump();
    unawaited(showSheet(context, '#second:example.org'));
    await tester.pump();
  }

  const firstRoom = DiscoverRoomEntry(
    roomId: '!first:example.org',
    name: 'First',
    alias: '#first:example.org',
    membership: SpaceRoomMembership.joined,
  );

  testWidgets('a dismissed sheet whose lookup ends late leaves the next one', (
    tester,
  ) async {
    final context = await pumpApp(tester);
    final first = showSheet(context, '#first:example.org');
    await finishAnimations(tester);
    await dismissAndShowNext(tester, context);

    lookups['#first:example.org']!.complete(firstRoom);
    await finishAnimations(tester);

    expect(await first, isNull);
    expect(find.text('#second:example.org'), findsOneWidget);
  });

  testWidgets('a dismissed sheet whose join ends late leaves the next one', (
    tester,
  ) async {
    final context = await pumpApp(tester);
    final first = showSheet(context, '#first:example.org');
    await finishAnimations(tester);
    lookups['#first:example.org']!.complete(null);
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Join'));
    await tester.pump();
    await dismissAndShowNext(tester, context);

    joins['#first:example.org']!.complete('!first:example.org');
    await finishAnimations(tester);

    expect(await first, isNull);
    expect(find.text('#second:example.org'), findsOneWidget);
  });

  group('membership', () {
    const club = DiscoverRoomEntry(
      roomId: '!club:example.org',
      name: 'Book Club',
      alias: '#club:example.org',
    );
    late StreamController<OwnMembershipChange> memberships;

    setUp(() => memberships = StreamController.broadcast());
    tearDown(() => memberships.close());

    Future<void> syncReports(
      WidgetTester tester,
      SpaceRoomMembership membership,
    ) async {
      memberships.add(
        OwnMembershipChange(roomId: club.roomId, membership: membership),
      );
      await tester.pump();
    }

    Finder button(String label) => find.widgetWithText(FilledButton, label);

    testWidgets('the offer follows the membership sync reports', (
      tester,
    ) async {
      final context = await pumpApp(tester);
      final opened = closedBy(
        showSheet(
          context,
          '#club:example.org',
          memberships: memberships.stream,
        ),
      );
      await finishAnimations(tester);
      lookups['#club:example.org']!.complete(club);
      await tester.pump();
      expect(button('Join'), findsOneWidget);

      await syncReports(tester, SpaceRoomMembership.invited);
      expect(button('Accept invite'), findsOneWidget);

      await syncReports(tester, SpaceRoomMembership.joined);
      expect(button('Open'), findsOneWidget);

      await syncReports(tester, SpaceRoomMembership.left);
      expect(button('Join'), findsOneWidget);

      await syncReports(tester, SpaceRoomMembership.joined);
      await tester.tap(button('Open'));
      await finishAnimations(tester);
      expect(opened.isClosed, isTrue);
      final room = opened.room;
      expect(room?.roomId, club.roomId);
      expect(room?.isJoined, isTrue);
    });

    testWidgets('a room the summary tells is joined opens without a tap', (
      tester,
    ) async {
      final context = await pumpApp(tester);
      final opened = closedBy(
        showSheet(
          context,
          '#club:example.org',
          memberships: memberships.stream,
        ),
      );
      await finishAnimations(tester);
      lookups['#club:example.org']!.complete(
        const DiscoverRoomEntry(
          roomId: '!club:example.org',
          name: 'Book Club',
          alias: '#club:example.org',
          membership: SpaceRoomMembership.joined,
        ),
      );
      await finishAnimations(tester);

      expect(opened.room?.roomId, club.roomId);
    });

    group('sync that overtakes the lookup', () {
      const joinedClub = DiscoverRoomEntry(
        roomId: '!club:example.org',
        name: 'Book Club',
        alias: '#club:example.org',
        membership: SpaceRoomMembership.joined,
      );

      Future<ClosedSheet> openWhileLookingUp(
        WidgetTester tester,
        SpaceRoomMembership reported,
        DiscoverRoomEntry found,
      ) async {
        final context = await pumpApp(tester);
        final opened = closedBy(
          showSheet(
            context,
            '#club:example.org',
            memberships: memberships.stream,
          ),
        );
        await finishAnimations(tester);
        expect(lookups, contains('#club:example.org'));
        await syncReports(tester, reported);
        lookups['#club:example.org']!.complete(found);
        await finishAnimations(tester);
        return opened;
      }

      testWidgets('a room left meanwhile does not open', (tester) async {
        final opened = await openWhileLookingUp(
          tester,
          SpaceRoomMembership.left,
          joinedClub,
        );

        expect(opened.isClosed, isFalse);
        expect(button('Join'), findsOneWidget);
        expect(button('Open'), findsNothing);
        Navigator.of(tester.element(button('Join'))).pop();
        await finishAnimations(tester);
        expect(opened.isClosed, isTrue);
        expect(opened.room, isNull);
      });

      testWidgets('a room banned from meanwhile does not open', (tester) async {
        await openWhileLookingUp(
          tester,
          SpaceRoomMembership.banned,
          joinedClub,
        );

        expect(button('Join'), findsOneWidget);
        expect(tester.widget<FilledButton>(button('Join')).onPressed, isNull);
      });

      testWidgets('a room joined meanwhile opens', (tester) async {
        final opened = await openWhileLookingUp(
          tester,
          SpaceRoomMembership.joined,
          club,
        );

        expect(opened.room?.roomId, club.roomId);
      });
    });

    testWidgets('a room the summary tells an invite to offers to accept it', (
      tester,
    ) async {
      final context = await pumpApp(tester);
      unawaited(
        showSheet(
          context,
          '#club:example.org',
          memberships: memberships.stream,
        ),
      );
      await finishAnimations(tester);
      lookups['#club:example.org']!.complete(
        const DiscoverRoomEntry(
          roomId: '!club:example.org',
          name: 'Book Club',
          alias: '#club:example.org',
          membership: SpaceRoomMembership.invited,
        ),
      );
      await tester.pump();

      expect(button('Accept invite'), findsOneWidget);
    });

    testWidgets('a join opens the room right away', (tester) async {
      final context = await pumpApp(tester);
      final opened = closedBy(
        showSheet(
          context,
          '#club:example.org',
          memberships: memberships.stream,
        ),
      );
      await finishAnimations(tester);
      lookups['#club:example.org']!.complete(club);
      await tester.pump();
      await tester.tap(button('Join'));
      await tester.pump();
      joins['#club:example.org']!.complete(club.roomId);
      await finishAnimations(tester);

      expect(opened.room?.roomId, club.roomId);
    });
  });
}

/// What a sheet resolved to, recorded instead of awaited so that a sheet
/// that wrongly stays open fails the test rather than hanging it.
class ClosedSheet {
  bool isClosed = false;
  DiscoverRoomEntry? room;
}

ClosedSheet closedBy(Future<DiscoverRoomEntry?> sheet) {
  final closed = ClosedSheet();
  unawaited(
    sheet.then((room) {
      closed
        ..isClosed = true
        ..room = room;
    }),
  );
  return closed;
}
