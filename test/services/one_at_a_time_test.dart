import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/one_at_a_time.dart';

void main() {
  test('a run asked for during another is dropped', () async {
    final flows = OneAtATime();
    final first = Completer<String>();
    var runs = 0;
    Future<String> flow() {
      runs++;
      return first.future;
    }

    final answer = flows.run(flow);
    expect(await flows.run(flow), isNull);
    expect(runs, 1);

    first.complete('done');
    expect(await answer, 'done');
  });

  test('the next run goes through once one is over, failed or not', () async {
    final flows = OneAtATime();
    await expectLater(
      flows.run<void>(() async => throw StateError('failed')),
      throwsStateError,
    );

    expect(await flows.run(() async => 'again'), 'again');
  });
}
