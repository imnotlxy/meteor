import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/silent_native.dart';
import '../../support/test_settings.dart';

typedef _Request = ({
  String? anchorMessageId,
  bool useServerSearch,
  bool useLocalIndex,
  String? serverNextBatch,
});

ChatMessage _result(String id) => ChatMessage(
  id: id,
  senderId: '@bob:test',
  senderName: 'Bob',
  body: 'meteor $id',
  timestamp: DateTime(2026, 1, 1),
);

Finder _hit(String id) => find.textContaining(id, findRichText: true);

final _scopeNote = find.text(
  'Only messages decrypted on this device are searched',
);

MessageSearchPage _indexPage(List<String> ids, {String? next}) =>
    MessageSearchPage(
      messages: ids.map(_result).toList(),
      reachedStart: next == null,
      searchedIndex: true,
      serverNextBatch: next,
    );

MessageSearchPage _serverPage(List<String> ids, {String? next}) =>
    MessageSearchPage(
      messages: [for (final id in ids) _result(id)],
      reachedStart: next == null,
      searchedOnServer: true,
      serverNextBatch: next,
    );

/// Opens the search page, searches and answers each request with the next of
/// [answers], which throws what is a [HubException].
Future<List<_Request>> _search(
  WidgetTester tester,
  List<Object> answers, {
  SearchIndexCoverage? coverage,
  Stream<({String roomId, SearchIndexCoverage coverage})>? coverageChanges,
}) async {
  MeteorNative.instanceForTesting = SyncEventsNative();
  addTearDown(() => MeteorNative.instanceForTesting = null);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  final requests = <_Request>[];
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: RoomMessageSearchPage(
          roomId: '!search:test',
          loadIndexCoverage: coverage == null ? null : (_) async => coverage,
          indexCoverageChanges: coverageChanges,
          cancelSearch: (roomId) async {},
          searchMessages:
              ({
                required String roomId,
                required String query,
                required MessageSearchFilter filter,
                String? anchorMessageId,
                required int limit,
                required int searchBackwardsLimit,
                required bool useServerSearch,
                required bool useLocalIndex,
                String? serverNextBatch,
              }) async {
                final answer = answers[requests.length];
                requests.add((
                  anchorMessageId: anchorMessageId,
                  useServerSearch: useServerSearch,
                  useLocalIndex: useLocalIndex,
                  serverNextBatch: serverNextBatch,
                ));
                return switch (answer) {
                  final MessageSearchPage page => page,
                  final HubException exception => throw exception,
                  _ => throw StateError('$answer is no answer'),
                };
              },
        ),
      ),
    ),
  );
  await tester.enterText(find.byType(TextField), 'meteor');
  await tester.pumpAndSettle(const Duration(milliseconds: 300));
  return requests;
}

void main() {
  const noResultsHint =
      'The server found no messages. Some servers cannot search Chinese, '
      'Japanese or Korean text.';

  testWidgets('a page the filters emptied does not read as the end', (
    tester,
  ) async {
    final requests = await _search(tester, [_serverPage([], next: 'page2')]);

    expect(requests, hasLength(1));
    expect(find.text('Continue searching'), findsOneWidget);
    expect(find.text(noResultsHint), findsNothing);
    expect(find.text('No messages found'), findsNothing);
  });

  testWidgets('continuing walks the cursor to the next match', (tester) async {
    final requests = await _search(tester, [
      _serverPage([], next: 'page2'),
      _serverPage([], next: 'page3'),
      _serverPage(['\$match'], next: 'page4'),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(requests.map((request) => request.serverNextBatch), [
      null,
      'page2',
      'page3',
    ]);
    expect(_hit('\$match'), findsOneWidget);
    expect(find.text('Continue searching'), findsOneWidget);
  });

  testWidgets('the hint only shows once the server has nothing left', (
    tester,
  ) async {
    await _search(tester, [_serverPage([], next: 'page2'), _serverPage([])]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(find.text(noResultsHint), findsOneWidget);
    expect(find.text('Search on this device'), findsOneWidget);
    expect(find.text('Continue searching'), findsNothing);
  });

  testWidgets('a repeated cursor ends the search', (tester) async {
    final requests = await _search(tester, [
      _serverPage([], next: 'last'),
      _serverPage([], next: 'last'),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(requests, hasLength(2));
    expect(find.text(noResultsHint), findsOneWidget);
  });

  testWidgets('a failed page keeps its results and retries its cursor', (
    tester,
  ) async {
    final requests = await _search(tester, [
      _serverPage(['\$first'], next: 'page2'),
      const HubException('slow down', code: HubErrorCode.rateLimited),
      _serverPage(['\$second']),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();
    expect(_hit('\$first'), findsOneWidget);
    expect(find.text('Search on this device'), findsNothing);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(requests.last.serverNextBatch, 'page2');
    expect(_hit('\$first'), findsOneWidget);
    expect(_hit('\$second'), findsOneWidget);
  });

  testWidgets('results of the index say where they come from and page on', (
    tester,
  ) async {
    final requests = await _search(tester, [
      _indexPage(['\$first'], next: 'index:2'),
      _indexPage(['\$second']),
    ]);

    expect(requests.first.useLocalIndex, isTrue);
    expect(_scopeNote, findsOneWidget);
    expect(find.textContaining('Look back'), findsNothing);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(requests.last.serverNextBatch, 'index:2');
    expect(_hit('\$first'), findsOneWidget);
    expect(_hit('\$second'), findsOneWidget);
  });

  testWidgets('an encrypted room offers no look back before the first search', (
    tester,
  ) async {
    MeteorNative.instanceForTesting = SyncEventsNative();
    addTearDown(() => MeteorNative.instanceForTesting = null);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: RoomMessageSearchPage(
            roomId: '!search:test',
            isRoomEncrypted: (roomId) async => true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Look back'), findsNothing);
  });

  testWidgets('the index leads on to history it cannot have', (tester) async {
    final requests = await _search(tester, [
      _indexPage(['\$first']),
      const MessageSearchPage(messages: [], reachedStart: true),
    ]);

    await tester.tap(find.text('Search older history'));
    await tester.pumpAndSettle();

    expect(requests.last.useLocalIndex, isFalse);
    expect(requests.last.useServerSearch, isFalse);
    expect(_scopeNote, findsNothing);
    expect(find.textContaining('Look back'), findsOneWidget);
  });

  testWidgets('an empty index search offers older history too', (tester) async {
    final requests = await _search(tester, [
      _indexPage([]),
      const MessageSearchPage(messages: [], reachedStart: true),
    ]);

    expect(_scopeNote, findsOneWidget);
    await tester.tap(find.text('Search older history'));
    await tester.pumpAndSettle();

    expect(requests.last.useLocalIndex, isFalse);
  });

  testWidgets('a room turning encrypted replaces server results by the index', (
    tester,
  ) async {
    await _search(tester, [
      _serverPage(['\$first'], next: 'page2'),
      _indexPage(['\$second']),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(_hit('\$first'), findsNothing);
    expect(_hit('\$second'), findsOneWidget);
  });

  testWidgets('a server without search offers the device search', (
    tester,
  ) async {
    final requests = await _search(tester, [
      const HubException('no /search', code: HubErrorCode.unsupported),
      const MessageSearchPage(messages: [], reachedStart: true),
    ]);

    await tester.tap(find.text('Search on this device'));
    await tester.pumpAndSettle();

    expect(requests.last.useServerSearch, isFalse);
    expect(find.text('No messages found'), findsOneWidget);
  });

  testWidgets('a failure of a later page also offers the device search', (
    tester,
  ) async {
    await _search(tester, [
      _serverPage(['\$first'], next: 'page2'),
      const HubException('no /search', code: HubErrorCode.unsupported),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(find.text('Search on this device'), findsOneWidget);
  });

  testWidgets('a local restart replaces the results and drops the cursor', (
    tester,
  ) async {
    final requests = await _search(tester, [
      _serverPage(['\$server'], next: 'page2'),
      MessageSearchPage(
        messages: [for (var i = 0; i < 25; i++) _result('\$local$i')],
        reachedStart: false,
      ),
      const MessageSearchPage(messages: [], reachedStart: true),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(_hit('\$server'), findsNothing);
    expect(_hit('\$local0'), findsOneWidget);
    expect(find.text('Continue searching'), findsNothing);

    await tester.drag(find.byType(ListView), const Offset(0, -5000));
    await tester.pumpAndSettle();

    expect(requests, hasLength(3));
    expect(requests.last.serverNextBatch, isNull);
    expect(requests.last.anchorMessageId, '\$local24');
  });

  group('the scope of the index', () {
    final oldest = DateTime(2024, 3, 9);
    const fetching = 'Indexed back to Mar 9, 2024, fetching older messages';
    const stopped = 'Indexed back to Mar 9, 2024';

    testWidgets('says how far back it goes while fetching', (tester) async {
      await _search(
        tester,
        [
          _indexPage(['\$hit']),
        ],
        coverage: SearchIndexCoverage(oldestIndexed: oldest, backfilling: true),
      );

      expect(find.text(fetching), findsOneWidget);
      expect(_scopeNote, findsNothing);
    });

    testWidgets('says how far back it goes while nothing is fetched', (
      tester,
    ) async {
      await _search(tester, [
        _indexPage(['\$hit']),
      ], coverage: SearchIndexCoverage(oldestIndexed: oldest));

      expect(find.text(stopped), findsOneWidget);
    });

    testWidgets('goes back to the general note once all is fetched', (
      tester,
    ) async {
      await _search(
        tester,
        [
          _indexPage(['\$hit']),
        ],
        coverage: SearchIndexCoverage(
          oldestIndexed: oldest,
          historyComplete: true,
        ),
      );

      expect(_scopeNote, findsOneWidget);
    });

    group('offers older history', () {
      final olderHistory = find.text('Search older history');
      final complete = SearchIndexCoverage(
        oldestIndexed: oldest,
        historyComplete: true,
      );

      testWidgets('below results while some is still missing', (tester) async {
        await _search(tester, [
          _indexPage(['\$hit']),
        ], coverage: SearchIndexCoverage(oldestIndexed: oldest));

        expect(olderHistory, findsOneWidget);
      });

      testWidgets('not below results once all is fetched', (tester) async {
        await _search(tester, [
          _indexPage(['\$hit']),
        ], coverage: complete);

        expect(_hit('\$hit'), findsOneWidget);
        expect(olderHistory, findsNothing);
      });

      testWidgets('without results while some is still missing', (
        tester,
      ) async {
        await _search(tester, [
          _indexPage([]),
        ], coverage: SearchIndexCoverage(oldestIndexed: oldest));

        expect(olderHistory, findsOneWidget);
      });

      testWidgets('not without results once all is fetched', (tester) async {
        await _search(tester, [_indexPage([])], coverage: complete);

        expect(find.text('No messages found'), findsOneWidget);
        expect(olderHistory, findsNothing);
      });

      testWidgets('until the last of it arrives', (tester) async {
        final changes =
            StreamController<({String roomId, SearchIndexCoverage coverage})>();
        addTearDown(changes.close);
        await _search(
          tester,
          [
            _indexPage(['\$hit']),
          ],
          coverage: SearchIndexCoverage(oldestIndexed: oldest),
          coverageChanges: changes.stream,
        );
        expect(olderHistory, findsOneWidget);

        changes.add((roomId: '!search:test', coverage: complete));
        await tester.pumpAndSettle();

        expect(olderHistory, findsNothing);
      });
    });

    testWidgets('follows the changes of its own room only', (tester) async {
      final changes =
          StreamController<({String roomId, SearchIndexCoverage coverage})>();
      addTearDown(changes.close);
      await _search(
        tester,
        [
          _indexPage(['\$hit']),
        ],
        coverage: SearchIndexCoverage(oldestIndexed: oldest),
        coverageChanges: changes.stream,
      );

      changes.add((
        roomId: '!other:test',
        coverage: const SearchIndexCoverage(historyComplete: true),
      ));
      await tester.pumpAndSettle();
      expect(find.text(stopped), findsOneWidget);

      changes.add((
        roomId: '!search:test',
        coverage: SearchIndexCoverage(oldestIndexed: oldest, backfilling: true),
      ));
      await tester.pumpAndSettle();
      expect(find.text(fetching), findsOneWidget);
    });
  });
}
