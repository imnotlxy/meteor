import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/thread_list_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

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

/// Holds every answer until the test gives it.
class _Threads extends FakeNative {
  _Threads() : super(failUnanswered: true) {
    responses['room_threads'] = (Map<String, Object?> args) {
      final answer = Completer<Object?>();
      asked.add((loadMore: args['loadMore'] == true, answer: answer));
      return answer.future;
    };
  }

  final List<({bool loadMore, Completer<Object?> answer})> asked = [];

  void give(int index, List<String> bodies, {bool endReached = false}) =>
      asked[index].answer.complete({
        'threads': [for (final body in bodies) _thread(body)],
        'endReached': endReached,
      });

  void fail(int index) =>
      asked[index].answer.complete(commandFailure('offline', 'network'));
}

void main() {
  late _Threads native;
  late ThreadListModel model;

  List<String?> roots() => [
    for (final thread in model.threads) thread.rootEventId,
  ];

  setUp(() {
    native = _Threads();
    MeteorNative.instanceForTesting = native;
    model = ThreadListModel(const AccountHub(null), '!room:localhost');
  });

  /// The first page, once Rust was asked for it.
  Future<void> firstPage(List<String> bodies, {bool endReached = false}) async {
    await pumpEventQueue();
    native.give(0, bodies, endReached: endReached);
    await pumpEventQueue();
  }

  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('loads the first page as it opens', () async {
    expect(model.isLoading, isTrue);
    await pumpEventQueue();
    expect(native.asked.single.loadMore, isFalse);

    await firstPage(['a', 'b']);

    expect(roots(), [r'$a', r'$b']);
    expect(model.isLoading, isFalse);
    expect(model.isLoadingMore, isFalse);
  });

  test('a reload keeps showing the threads it has', () async {
    await firstPage(['a']);

    final reloading = model.reload();
    await pumpEventQueue();
    expect(model.isLoading, isFalse);
    expect(roots(), [r'$a']);
    native.give(1, ['a', 'new']);
    await reloading;

    expect(roots(), [r'$a', r'$new']);
  });

  test('loads more once, and not while something else loads', () async {
    unawaited(model.loadMore());
    await pumpEventQueue();
    expect(native.asked, hasLength(1), reason: 'the first page is loading');
    await firstPage(['a']);

    final more = model.loadMore();
    unawaited(model.loadMore());
    await pumpEventQueue();
    expect(model.isLoadingMore, isTrue);
    expect(native.asked, hasLength(2));
    expect(native.asked[1].loadMore, isTrue);
    native.give(1, ['a', 'b']);
    await more;

    expect(roots(), [r'$a', r'$b']);
    expect(model.isLoadingMore, isFalse);
  });

  test('loads no more past the oldest thread', () async {
    await firstPage(['a'], endReached: true);

    await model.loadMore();

    expect(native.asked, hasLength(1));
  });

  test('a failure stops loading more until a reload', () async {
    await firstPage(['a']);
    final more = model.loadMore();
    await pumpEventQueue();
    native.fail(1);
    await more;
    expect(model.error?.code, HubErrorCode.network);
    expect(roots(), [r'$a']);

    await model.loadMore();
    expect(native.asked, hasLength(2));

    final reloading = model.reload();
    await pumpEventQueue();
    native.give(2, ['a']);
    await reloading;
    expect(model.error, isNull);
    unawaited(model.loadMore());
    await pumpEventQueue();
    expect(native.asked, hasLength(4));
  });

  test('a reload makes the page still on its way stale', () async {
    await firstPage(['a']);
    final more = model.loadMore();
    final reloading = model.reload();
    await pumpEventQueue();
    expect(model.isLoadingMore, isFalse);

    native.give(2, ['fresh']);
    await reloading;
    native.give(1, ['a', 'stale']);
    await more;

    expect(roots(), [r'$fresh']);
  });

  test('of two reloads answering out of order, the later one counts', () async {
    await firstPage(['a']);
    final first = model.reload();
    final second = model.reload();
    await pumpEventQueue();

    native.give(2, ['second']);
    await second;
    native.give(1, ['first']);
    await first;

    expect(roots(), [r'$second']);
  });

  test(
    'a first load that failed has no threads and can be tried again',
    () async {
      await pumpEventQueue();
      native.fail(0);
      await pumpEventQueue();
      expect(model.isLoading, isFalse);
      expect(model.error, isNotNull);
      expect(model.threads, isEmpty);

      final reloading = model.reload();
      expect(model.isLoading, isTrue);
      await pumpEventQueue();
      native.give(1, ['a']);
      await reloading;

      expect(roots(), [r'$a']);
    },
  );
}
