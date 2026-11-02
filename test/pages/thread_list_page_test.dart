import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/thread_list_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

class _ThreadsRequest {
  final bool loadMore;
  final Completer<List<String>> answer = Completer();

  _ThreadsRequest(this.loadMore);

  /// Answers with threads whose roots read [bodies].
  void complete(List<String> bodies) => answer.complete(bodies);
}

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final List<_ThreadsRequest> requests = [];

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name != 'room_threads') {
      return const NativeCommandResult(
        ok: false,
        error: 'not faked',
        json: null,
        bytes: null,
      );
    }
    final request = _ThreadsRequest(args['loadMore'] == true);
    requests.add(request);
    final bodies = await request.answer.future;
    return NativeCommandResult(
      ok: true,
      error: null,
      json: jsonEncode({
        'threads': [for (final body in bodies) _thread(body)],
        'endReached': false,
      }),
      bytes: null,
    );
  }
}

Map<String, Object?> _thread(String body) => {
  'root': {
    'eventId': '\$$body',
    'senderId': '@alice:localhost',
    'senderName': 'Alice',
    'preview': {'type': 'text', 'body': body},
    'timestampMillis': DateTime(2026, 11).millisecondsSinceEpoch,
  },
  'numReplies': 1,
};

Widget _app() => const MaterialApp(
  locale: Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: ThreadListPage(roomId: '!room:localhost', roomName: 'Room'),
);

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> refresh(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pump();
  }

  testWidgets('of two reloads answering out of order, the later one shows', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    native.requests.single.complete(['initial']);
    await tester.pumpAndSettle();

    await refresh(tester);
    await refresh(tester);
    expect(native.requests, hasLength(3));
    native.requests[2].complete(['newer']);
    await tester.pumpAndSettle();
    native.requests[1].complete(['older']);
    await tester.pumpAndSettle();

    expect(find.text('newer'), findsOneWidget);
    expect(find.text('older'), findsNothing);
  });

  testWidgets('a reload drops the page loading meanwhile and loads no more '
      'pages until it is done', (tester) async {
    await tester.pumpWidget(_app());
    native.requests.single.complete([for (var i = 0; i < 30; i++) 'old $i']);
    await tester.pumpAndSettle();

    await tester.drag(find.byType(ListView), const Offset(0, -20000));
    await tester.pump();
    final loadMore = native.requests.last;
    expect(loadMore.loadMore, isTrue);

    await refresh(tester);
    final reload = native.requests.last;
    expect(reload.loadMore, isFalse);
    await tester.drag(find.byType(ListView), const Offset(0, -20000));
    await tester.pump();
    expect(native.requests.last, same(reload));

    reload.complete(['fresh']);
    await tester.pump();
    loadMore.complete([for (var i = 0; i < 40; i++) 'old $i']);
    await tester.pump();

    expect(find.text('fresh'), findsOneWidget);
    expect(find.text('old 0'), findsNothing);
  });
}
