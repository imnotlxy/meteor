import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'fake_rust.dart';

void main() {
  late FakeRust rust;

  setUp(() => rust = FakeRust());
  tearDown(() => rust.close());

  void answer(int request, Map<String, Object?> result) => rust.port.sendPort
      .send(jsonEncode({'type': 'probed', 'request': request, ...result}));

  test(
    'a probe the caller gives up on is cancelled and answers null',
    () async {
      final cancel = Completer<void>();
      final probing = rust.backend.probeVideo(
        'file:///video.webm',
        '/tmp/still.jpg',
        cancelled: cancel.future,
      );
      expect(await isDone(probing), isFalse);

      cancel.complete();
      await pumpEventQueue();
      expect(rust.cancelledProbes, [1]);
      answer(1, {
        'failure': {'kind': 'cancelled'},
      });
      expect(await probing, isNull);
    },
  );

  test('a probe that answered is not cancelled afterwards', () async {
    final cancel = Completer<void>();
    final probing = rust.backend.probeVideo(
      'file:///video.webm',
      '/tmp/still.jpg',
      cancelled: cancel.future,
    );
    answer(1, {
      'probe': {
        'width': 320,
        'height': 180,
        'durationMs': 2000,
        'thumbnailWidth': 320,
        'thumbnailHeight': 180,
      },
    });
    expect((await probing)?.width, 320);

    cancel.complete();
    await pumpEventQueue();
    expect(rust.cancelledProbes, isEmpty);
  });
}
