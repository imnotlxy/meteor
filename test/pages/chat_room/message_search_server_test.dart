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
  List<Object> answers,
) async {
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
                String? serverNextBatch,
              }) async {
                final answer = answers[requests.length];
                requests.add((
                  anchorMessageId: anchorMessageId,
                  useServerSearch: useServerSearch,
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
}
