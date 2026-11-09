import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/new_direct_chat_page.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';
import 'package:meteor/services/native/hub.dart';

const _offline = HubException(
  'Failed to search the user directory: connection refused',
  code: HubErrorCode.network,
);

const _bob = DirectChatUserEntry(displayName: 'Bob', mxid: '@bob:hs');

Widget _app(Widget home) =>
    MaterialApp(localizationsDelegates: appLocalizationsDelegates, home: home);

Future<void> _search(WidgetTester tester, String query) async {
  await tester.enterText(find.byType(SearchBar), query);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pumpAndSettle();
}

Future<DirectChatUserEntry?> _noUserLookup(String query) async => null;

Future<DiscoverRoomEntry?> _noRoomLookup(String query) async => null;

OwnKnocks _ownKnocks() => OwnKnocks(changes: const Stream.empty());

void main() {
  group('new direct chat', () {
    testWidgets('a failed search shows an error with retry, not "no users"', (
      tester,
    ) async {
      final queries = <String>[];
      Future<List<DirectChatUserEntry>> search(
        String query, {
        CommandCancellation? cancellation,
      }) async {
        queries.add(query);
        throw _offline;
      }

      await tester.pumpWidget(
        _app(NewDirectChatPage(searchUsers: search, lookupUser: _noUserLookup)),
      );
      await _search(tester, 'bob');

      expect(find.text('No users found.'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Search failed: No network connection'), findsOneWidget);
      expect(find.textContaining('connection refused'), findsNothing);

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(queries, ['bob', 'bob']);
    });

    testWidgets('a search going on through a failure shows it, and the '
        'results replace it', (tester) async {
      final answer = Completer<List<DirectChatUserEntry>>();
      CommandCancellation? running;
      Future<List<DirectChatUserEntry>> search(
        String query, {
        CommandCancellation? cancellation,
      }) {
        running = cancellation;
        return answer.future;
      }

      await tester.pumpWidget(
        _app(NewDirectChatPage(searchUsers: search, lookupUser: _noUserLookup)),
      );
      await tester.enterText(find.byType(SearchBar), 'bob');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      running?.onTrouble?.call(_offline);
      await tester.pump();

      expect(find.text('Search failed: No network connection'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      answer.complete(const [_bob]);
      await tester.pumpAndSettle();

      expect(find.text('Search failed: No network connection'), findsNothing);
      expect(find.text('Bob'), findsOneWidget);
    });

    testWidgets('leaving a search cancels it', (tester) async {
      CommandCancellation? running;
      Future<List<DirectChatUserEntry>> search(
        String query, {
        CommandCancellation? cancellation,
      }) {
        running = cancellation;
        return Completer<List<DirectChatUserEntry>>().future;
      }

      await tester.pumpWidget(
        _app(NewDirectChatPage(searchUsers: search, lookupUser: _noUserLookup)),
      );
      await tester.enterText(find.byType(SearchBar), 'bob');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(running?.isCancelled, isFalse);

      await tester.pumpWidget(const SizedBox());

      expect(running?.isCancelled, isTrue);
    });

    testWidgets('a full user ID stays usable when the directory fails', (
      tester,
    ) async {
      Future<List<DirectChatUserEntry>> search(
        String query, {
        CommandCancellation? cancellation,
      }) async {
        throw _offline;
      }

      Future<DirectChatUserEntry?> lookup(String query) async =>
          DirectChatUserEntry(displayName: query, mxid: query);

      await tester.pumpWidget(
        _app(NewDirectChatPage(searchUsers: search, lookupUser: lookup)),
      );
      await _search(tester, '@bob:example.org');

      expect(find.text('Search failed: No network connection'), findsOneWidget);
      final tile = tester.widget<ListTile>(find.byType(ListTile));
      expect((tile.subtitle! as Text).data, '@bob:example.org');
      expect(tile.onTap, isNotNull);
    });

    testWidgets('the exact user shows while the directory is still searching', (
      tester,
    ) async {
      final directory = Completer<List<DirectChatUserEntry>>();
      Future<DirectChatUserEntry?> lookup(String query) async =>
          DirectChatUserEntry(displayName: query, mxid: query);

      await tester.pumpWidget(
        _app(
          NewDirectChatPage(
            searchUsers: (_, {cancellation}) => directory.future,
            lookupUser: lookup,
          ),
        ),
      );
      await tester.enterText(find.byType(SearchBar), '@bob:example.org');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      final tile = tester.widget<ListTile>(find.byType(ListTile));
      expect((tile.subtitle! as Text).data, '@bob:example.org');
      expect(tile.onTap, isNotNull);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      directory.complete(const []);
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });

    testWidgets('directory results show while the exact lookup is stuck', (
      tester,
    ) async {
      final lookup = Completer<DirectChatUserEntry?>();
      await tester.pumpWidget(
        _app(
          NewDirectChatPage(
            searchUsers: (_, {cancellation}) async => const [_bob],
            lookupUser: (_) => lookup.future,
          ),
        ),
      );
      await tester.enterText(find.byType(SearchBar), '@bob:hs');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      expect(find.text('Bob'), findsOneWidget);

      lookup.complete(
        const DirectChatUserEntry(displayName: '@bob:hs', mxid: '@bob:hs'),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ListTile), findsOneWidget);
      expect(find.text('Bob'), findsOneWidget);
    });

    testWidgets('a stale failure does not replace newer results', (
      tester,
    ) async {
      final staleFailure = Completer<List<DirectChatUserEntry>>();
      Future<List<DirectChatUserEntry>> search(
        String query, {
        CommandCancellation? cancellation,
      }) {
        if (query == 'bo') {
          return staleFailure.future;
        }
        return Future.value(const [_bob]);
      }

      await tester.pumpWidget(
        _app(NewDirectChatPage(searchUsers: search, lookupUser: _noUserLookup)),
      );
      await tester.enterText(find.byType(SearchBar), 'bo');
      await tester.pump(const Duration(milliseconds: 300));
      await _search(tester, 'bob');
      staleFailure.completeError(_offline);
      await tester.pumpAndSettle();

      expect(find.text('Bob'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
    });

    testWidgets('an older request for the same query cannot override a newer '
        'one', (tester) async {
      final first = Completer<List<DirectChatUserEntry>>();
      var calls = 0;
      Future<List<DirectChatUserEntry>> search(
        String query, {
        CommandCancellation? cancellation,
      }) {
        calls++;
        if (calls == 1) return first.future;
        return Future.value(const [_bob]);
      }

      await tester.pumpWidget(
        _app(NewDirectChatPage(searchUsers: search, lookupUser: _noUserLookup)),
      );
      await tester.enterText(find.byType(SearchBar), 'bob');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(SearchBar), 'boba');
      await tester.pump(const Duration(milliseconds: 100));
      await _search(tester, 'bob');
      expect(find.text('Bob'), findsOneWidget);
      first.completeError(_offline);
      await tester.pumpAndSettle();

      expect(find.text('Bob'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
    });
  });

  group('discover', () {
    testWidgets('a failed room search shows an error with retry', (
      tester,
    ) async {
      var calls = 0;
      Future<List<DiscoverRoomEntry>> discover({
        required String homeserver,
        required String query,
        required bool spacesOnly,
        CommandCancellation? cancellation,
      }) async {
        calls++;
        throw _offline;
      }

      await tester.pumpWidget(
        _app(
          DiscoverPage(
            ownKnocks: _ownKnocks,
            discoverRooms: discover,
            lookupRoomAddress: _noRoomLookup,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Search failed: No network connection'), findsOneWidget);

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(calls, 2);
    });

    testWidgets('an entered room address stays joinable when the directory '
        'fails', (tester) async {
      Future<List<DiscoverRoomEntry>> discover({
        required String homeserver,
        required String query,
        required bool spacesOnly,
        CommandCancellation? cancellation,
      }) async {
        throw _offline;
      }

      Future<DiscoverRoomEntry?> lookup(String query) async =>
          DiscoverRoomEntry(roomId: '', name: query, alias: query);

      await tester.pumpWidget(
        _app(
          DiscoverPage(
            discoverRooms: discover,
            lookupRoomAddress: lookup,
            ownKnocks: _ownKnocks,
            previewRoom: (_, {via = const []}) async => const RoomPreview(),
          ),
        ),
      );
      await _search(tester, '#club:example.org');

      expect(find.text('Search failed: No network connection'), findsOneWidget);
      await tester.tap(
        find.widgetWithText(ListTile, '#club:example.org').first,
      );
      await tester.pumpAndSettle();
      final join = tester.widget<FilledButton>(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.widgetWithText(FilledButton, 'Join'),
        ),
      );
      expect(join.onPressed, isNotNull);
    });

    testWidgets('changing the search away and back drops the older answer', (
      tester,
    ) async {
      final first = Completer<List<DiscoverRoomEntry>>();
      var calls = 0;
      Future<List<DiscoverRoomEntry>> discover({
        required String homeserver,
        required String query,
        required bool spacesOnly,
        CommandCancellation? cancellation,
      }) {
        calls++;
        if (calls == 2) return first.future;
        return Future.value(const [
          DiscoverRoomEntry(roomId: '!c:hs', name: 'Club', alias: '#c:hs'),
        ]);
      }

      await tester.pumpWidget(
        _app(
          DiscoverPage(
            ownKnocks: _ownKnocks,
            discoverRooms: discover,
            lookupRoomAddress: _noRoomLookup,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(SearchBar), 'club');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(SearchBar), 'clubs');
      await tester.pump(const Duration(milliseconds: 100));
      await _search(tester, 'club');
      expect(find.text('Club'), findsOneWidget);

      first.completeError(_offline);
      await tester.pumpAndSettle();
      expect(find.text('Club'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
    });
  });
}
