import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/global_search_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/silent_native.dart';
import '../support/test_settings.dart';

typedef _Request = ({
  String query,
  MessageSearchFilter filter,
  bool useServerSearch,
  String? cursor,
});

GlobalMessageSearchResult _found(String id, {String room = '!tea:test'}) =>
    GlobalMessageSearchResult(
      roomId: room,
      message: ChatMessage(
        id: id,
        senderId: '@bob:test',
        senderName: 'Bob',
        body: 'meteor shower $id',
        timestamp: DateTime(2026, 1, 1),
      ),
    );

GlobalMessageSearchPage _page(
  List<GlobalMessageSearchResult> results, {
  String? cursor,
  bool stored = false,
  bool skipped = false,
  bool restarted = false,
}) => GlobalMessageSearchPage(
  results: results,
  cursor: cursor,
  searchedStoredMessages: stored,
  skippedEncryptedRooms: skipped,
  restarted: restarted,
);

Finder _hit(String id) => find.textContaining(id, findRichText: true);

const _indexScope =
    'Encrypted rooms: only messages decrypted on this device are searched';
const _storedScope =
    'Other rooms: only messages loaded on this device are searched';
const _encryptedSkipped =
    'Encrypted rooms were not searched: their index cannot look for this';

/// What the page asked of the native side, and what came of it.
class _Search {
  final List<_Request> requests = [];
  int cancellations = 0;
  GlobalMessageSearchResult? opened;
  bool closed = false;
}

/// Opens the page from a button, so that what it pops can be told, and
/// answers each search with the next of [answers]: a page, a [HubException]
/// to throw, or a [Completer] of either to answer later.
Future<_Search> _open(
  WidgetTester tester,
  List<Object> answers, {
  String initialQuery = 'meteor',
  bool useServerSearch = true,
  Future<void> Function()? cancel,
  bool staysSearching = false,
}) async {
  MeteorNative.instanceForTesting = SyncEventsNative();
  addTearDown(() => MeteorNative.instanceForTesting = null);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  if (!useServerSearch) {
    await tester.runAsync(() => settings.setUseServerMessageSearch(false));
  }
  final search = _Search();
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            child: const Text('open'),
            onPressed: () async {
              search.opened = await Navigator.of(context)
                  .push<GlobalMessageSearchResult>(
                    MaterialPageRoute(
                      builder: (context) => GlobalSearchPage(
                        initialQuery: initialQuery,
                        roomOf: (roomId) => roomId == '!tea:test'
                            ? (
                                name: 'Tea room',
                                avatarUrl: null,
                                isSpace: false,
                              )
                            : null,
                        cancelSearch:
                            cancel ?? () async => search.cancellations++,
                        searchMessages:
                            ({
                              required String query,
                              required MessageSearchFilter filter,
                              required int limit,
                              required bool useServerSearch,
                              String? cursor,
                            }) async {
                              var answer = answers[search.requests.length];
                              search.requests.add((
                                query: query,
                                filter: filter,
                                useServerSearch: useServerSearch,
                                cursor: cursor,
                              ));
                              if (answer is Completer<Object>) {
                                answer = await answer.future;
                              }
                              return switch (answer) {
                                final GlobalMessageSearchPage page => page,
                                final HubException exception => throw exception,
                                _ => throw StateError('$answer is no answer'),
                              };
                            },
                      ),
                    ),
                  );
              search.closed = true;
            },
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  if (staysSearching) {
    // The progress indicator never settles.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  } else {
    await tester.pumpAndSettle();
  }
  return search;
}

const _serverDown = HubException('down', code: HubErrorCode.server);
const _offline = HubException('offline', code: HubErrorCode.network);

void main() {
  testWidgets('a result names its room and sender and marks the word', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one'), _found(r'$two', room: '!gone:test')]),
    ]);

    expect(search.requests.single, (
      query: 'meteor',
      filter: MessageSearchFilter.none,
      useServerSearch: true,
      cursor: null,
    ));
    expect(find.text('Tea room'), findsOneWidget);
    expect(find.text('!gone:test'), findsOneWidget);
    expect(find.text('Bob'), findsNWidgets(2));
    final snippet = tester.widget<RichText>(_hit(r'$one')).text as TextSpan;
    final marked = snippet.children!.cast<TextSpan>().firstWhere(
      (span) => span.text == 'meteor',
    );
    expect(marked.style?.backgroundColor, isNotNull);
    expect(find.text(_indexScope), findsOneWidget);
    expect(find.text(_storedScope), findsNothing);
  });

  testWidgets('tapping a result closes the page with it', (tester) async {
    final search = await _open(tester, [
      _page([_found(r'$one'), _found(r'$two')]),
    ]);

    await tester.tap(_hit(r'$two'));
    await tester.pumpAndSettle();

    expect(search.opened?.roomId, '!tea:test');
    expect(search.opened?.message.id, r'$two');
    expect(search.cancellations, 0);
  });

  testWidgets('the arrow keys and Enter open a result', (tester) async {
    final search = await _open(tester, [
      _page([_found(r'$one'), _found(r'$two')]),
    ]);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(search.opened?.message.id, r'$two');
  });

  testWidgets('the cursor of a page gets the next, which is appended', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')], cursor: 'run1'),
      _page([_found(r'$two')]),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();

    expect(search.requests.map((request) => request.cursor), [null, 'run1']);
    expect(_hit(r'$one'), findsOneWidget);
    expect(_hit(r'$two'), findsOneWidget);
    expect(find.text('Continue searching'), findsNothing);
  });

  testWidgets('a page of the search started over replaces what was found', (
    tester,
  ) async {
    await _open(tester, [
      _page([for (var i = 0; i < 25; i++) _found('\$a$i')], cursor: 'run1'),
      _page([
        _found(r'$first'),
        for (var i = 0; i < 25; i++) _found('\$b$i'),
      ], restarted: true),
    ]);

    await tester.drag(find.byType(ListView), const Offset(0, -5000));
    await tester.pumpAndSettle();

    expect(_hit(r'$a'), findsNothing);
    expect(_hit(r'$first'), findsOneWidget);
  });

  testWidgets('a search started over forgets the result the keys chose', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')], cursor: 'run1'),
      _page([_found(r'$other')], restarted: true),
    ]);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(_hit(r'$other'), findsOneWidget);
    expect(search.closed, isFalse);
  });

  testWidgets('scrolling to the end loads the next page', (tester) async {
    final search = await _open(tester, [
      _page([for (var i = 0; i < 25; i++) _found('\$a$i')], cursor: 'run1'),
      _page([_found(r'$last')]),
    ]);

    await tester.drag(find.byType(ListView), const Offset(0, -5000));
    await tester.pumpAndSettle();

    expect(search.requests.map((request) => request.cursor), [null, 'run1']);
  });

  testWidgets('a page that failed is asked for again with its cursor', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')], cursor: 'run1'),
      _offline,
      _page([_found(r'$two')]),
    ]);

    await tester.tap(find.text('Continue searching'));
    await tester.pumpAndSettle();
    expect(_hit(r'$one'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(search.requests.map((request) => request.cursor), [
      null,
      'run1',
      'run1',
    ]);
    expect(_hit(r'$two'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a search the server cannot run can go on on the device', (
    tester,
  ) async {
    final search = await _open(tester, [
      _serverDown,
      _page([_found(r'$one')], stored: true),
    ]);

    await tester.tap(find.text('Search on this device'));
    await tester.pumpAndSettle();

    expect(search.requests.map((request) => request.useServerSearch), [
      true,
      false,
    ]);
    expect(_hit(r'$one'), findsOneWidget);
    expect(find.text(_storedScope), findsOneWidget);
  });

  testWidgets('being offline does not offer the device instead', (
    tester,
  ) async {
    await _open(tester, [_offline]);

    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Search on this device'), findsNothing);
  });

  testWidgets('with server search off the server is not asked', (tester) async {
    final search = await _open(tester, [
      _page([], stored: true),
    ], useServerSearch: false);

    expect(search.requests.single.useServerSearch, isFalse);
    expect(find.text('No messages found'), findsOneWidget);
    expect(find.text('Search on this device'), findsNothing);
    expect(find.text(_storedScope), findsOneWidget);
  });

  testWidgets('nothing found on the server offers the device', (tester) async {
    await _open(tester, [_page([])]);

    expect(find.text('No messages found'), findsOneWidget);
    expect(find.text('Search on this device'), findsOneWidget);
  });

  testWidgets('encrypted rooms left out are told of', (tester) async {
    await _open(tester, [
      _page([_found(r'$one')], skipped: true),
    ]);

    expect(find.text(_encryptedSkipped), findsOneWidget);
    expect(find.text(_indexScope), findsNothing);
  });

  testWidgets('without a query nothing is searched', (tester) async {
    final search = await _open(tester, [], initialQuery: '');

    expect(search.requests, isEmpty);
    expect(
      find.text('Type a keyword to search the messages of all your rooms'),
      findsOneWidget,
    );
    expect(find.text('Sender'), findsNothing);
    expect(find.text('Date'), findsOneWidget);
  });

  testWidgets('a new query stops the search in flight before it starts', (
    tester,
  ) async {
    final first = Completer<Object>();
    final cancelled = Completer<void>();
    var cancellations = 0;
    final search = await _open(
      tester,
      [
        first,
        _page([_found(r'$comet')]),
      ],
      cancel: () {
        cancellations++;
        return cancelled.future;
      },
      staysSearching: true,
    );
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'comet');
    await tester.pump(const Duration(milliseconds: 300));
    expect(cancellations, 1);
    expect(search.requests, hasLength(1));

    cancelled.complete();
    await tester.pumpAndSettle();
    expect(search.requests.last.query, 'comet');

    first.complete(_page([_found(r'$stale')]));
    await tester.pumpAndSettle();
    expect(_hit(r'$comet'), findsOneWidget);
    expect(_hit(r'$stale'), findsNothing);
  });

  testWidgets('closing the page stops the search in flight', (tester) async {
    final search = await _open(tester, [
      Completer<Object>(),
    ], staysSearching: true);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(search.closed, isTrue);
    expect(search.opened, isNull);
    expect(search.cancellations, 1);
  });

  testWidgets('a search that ended is not cancelled on closing', (
    tester,
  ) async {
    final search = await _open(tester, [
      _page([_found(r'$one')]),
    ]);

    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(search.cancellations, 0);
  });
}
