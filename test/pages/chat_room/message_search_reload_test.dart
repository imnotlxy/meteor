import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/chat_room/message_search.dart';

import '../../support/silent_native.dart';
import '../../support/test_settings.dart';

ChatMessage _message(String id, String body) => ChatMessage(
  id: id,
  senderId: '@alice:test',
  senderName: 'Alice',
  body: body,
  timestamp: DateTime(2026, 10, 30),
);

MessageSearchPage _page(List<ChatMessage> messages) =>
    MessageSearchPage(messages: messages, reachedStart: true);

Finder _hit(String text) => find.textContaining(text, findRichText: true);

/// The words marked in the snippet that contains [text].
List<String> _markedIn(WidgetTester tester, String text) {
  final snippet = tester.widget<RichText>(_hit(text).first).text;
  final marked = <String>[];
  snippet.visitChildren((span) {
    if (span is TextSpan &&
        span.text != null &&
        span.style?.backgroundColor != null) {
      marked.add(span.text!);
    }
    return true;
  });
  return marked;
}

/// Opens the search of a room whose searches each wait for an answer from
/// [answers], by query.
Future<void> _open(
  WidgetTester tester,
  Map<String, Completer<MessageSearchPage>> answers,
) async {
  tester.view.physicalSize = const Size(800, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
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
          searchMessages: ({
            required String roomId,
            required String query,
            required MessageSearchFilter filter,
            String? anchorMessageId,
            required int limit,
            required int searchBackwardsLimit,
            bool useServerSearch = false,
            bool useLocalIndex = false,
            String? serverNextBatch,
          }) => answers[query]!.future,
        ),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _type(WidgetTester tester, String query) async {
  await tester.enterText(find.byType(TextField), query);
  await tester.pump(const Duration(milliseconds: 250));
  await tester.pump();
}

void main() {
  useSilentNative();

  testWidgets('the results of a query stay, marked for it, while the next '
      'query is searched', (tester) async {
    final meteor = Completer<MessageSearchPage>();
    final comet = Completer<MessageSearchPage>();
    await _open(tester, {'meteor': meteor, 'comet': comet});
    await _type(tester, 'meteor');
    meteor.complete(_page([_message(r'$one', 'a meteor shower')]));
    await tester.pumpAndSettle();
    expect(_markedIn(tester, 'shower'), ['meteor']);

    await _type(tester, 'comet');
    expect(_hit('shower'), findsOneWidget);
    expect(_markedIn(tester, 'shower'), ['meteor']);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    comet.complete(_page([_message(r'$two', 'a comet tail')]));
    await tester.pumpAndSettle();
    expect(_hit('shower'), findsNothing);
    expect(_markedIn(tester, 'tail'), ['comet']);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('a query that finds nothing says so in place of the results '
      'before', (tester) async {
    final meteor = Completer<MessageSearchPage>();
    final comet = Completer<MessageSearchPage>();
    await _open(tester, {'meteor': meteor, 'comet': comet});
    await _type(tester, 'meteor');
    meteor.complete(_page([_message(r'$one', 'a meteor shower')]));
    await tester.pumpAndSettle();

    await _type(tester, 'comet');
    comet.complete(_page(const []));
    await tester.pumpAndSettle();
    expect(_hit('shower'), findsNothing);
    expect(find.text('No messages found'), findsOneWidget);
  });
}
