import 'dart:async';
import 'dart:ffi';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/ring_watch.dart';

void main() {
  late List<String> calls;
  late WorkOps ops;

  setUp(() {
    calls = [];
    ops = (
      create: () {
        calls.add('new');
        return Pointer.fromAddress(0x40);
      },
      cancel: (work) => calls.add('cancel ${work.address}'),
      free: (work) => calls.add('free ${work.address}'),
    );
  });

  test(
    'a watch called off before it returns is cancelled, then freed',
    () async {
      final returned = Completer<int>();
      int? given;
      final watch = RingWatch.running((work) {
        given = work;
        return returned.future;
      }, ops);
      watch.cancel();
      returned.complete(-1);
      expect(await watch.end, RingEnd.untold);
      expect(given, 0x40);
      expect(calls, ['new', 'cancel 64', 'free 64']);
    },
  );

  test('once the watch returned, its token is gone for cancelling', () async {
    final watch = RingWatch.running((work) async => 2, ops);
    expect(await watch.end, RingEnd.callerLeft);
    watch.cancel();
    expect(calls, ['new', 'free 64']);
  });

  test(
    'a cancel in the turn the watch returns finds the token freed',
    () async {
      final returned = Completer<int>();
      final watch = RingWatch.running((work) => returned.future, ops);
      unawaited(watch.end.then((_) => watch.cancel()));
      returned.complete(0);
      await watch.end;
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['new', 'free 64']);
    },
  );

  test('a watch that fails tells nothing, and still frees its token', () async {
    final watch = RingWatch.running(
      (work) => Future.error(StateError('')),
      ops,
    );
    expect(await watch.end, RingEnd.untold);
    watch.cancel();
    expect(calls, ['new', 'free 64']);
  });

  test('a token is freed once', () {
    final token = WorkToken(ops)..free();
    token
      ..free()
      ..cancel();
    expect(calls, ['new', 'free 64']);
  });
}
