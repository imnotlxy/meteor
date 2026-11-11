import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/screen_cast_capture.dart';
import 'package:meteor/services/call/screen_cast_portal.dart';

class _FakeShare implements ScreenCastShare {
  _FakeShare(this.sourceId);

  @override
  final String sourceId;
  final _picked = Completer<ScreenCastPick>();
  final _ended = Completer<ScreenCastEnd>();
  var closes = 0;

  @override
  Future<ScreenCastPick> get picked => _picked.future;

  @override
  Future<ScreenCastEnd> get ended => _ended.future;

  void answer(ScreenCastPick pick) => _picked.complete(pick);

  /// As the system ends a share that was ready.
  void end([ScreenCastEnd end = ScreenCastEnd.ended]) => _ended.complete(end);

  @override
  void close() {
    if (_ended.isCompleted) return;
    closes++;
    if (!_picked.isCompleted) _picked.complete(ScreenCastPick.cancelled);
    if (!_ended.isCompleted) _ended.complete(ScreenCastEnd.ended);
  }
}

class _FakePortal implements ScreenCastPortal {
  final shares = <_FakeShare>[];

  @override
  ScreenCastShare? open({bool showCursor = true}) {
    final share = _FakeShare('source-${shares.length + 1}');
    shares.add(share);
    return share;
  }
}

class _FakeWatch implements ScreenShareSourceWatch {
  _FakeWatch(this.source);

  final String source;
  final _gone = Completer<void>();
  var closes = 0;

  @override
  Future<void> get gone => _gone.future;

  /// As the window is closed or the display goes away.
  void goAway() {
    if (!_gone.isCompleted) _gone.complete();
  }

  @override
  void close() {
    closes++;
    goAway();
  }
}

class _FakeWatcher implements ScreenShareSourceWatcher {
  final watches = <_FakeWatch>[];

  @override
  ScreenShareSourceWatch watch(String source) {
    final watch = _FakeWatch(source);
    watches.add(watch);
    return watch;
  }
}

void main() {
  group('capturer', () {
    late _FakePortal portal;
    late ScreenCastCapturer capturer;
    setUp(() {
      portal = _FakePortal();
      capturer = ScreenCastCapturer(portal);
    });

    test(
      'captures what the user picked, under the share it lasts with',
      () async {
        final sources = <String>[];
        final capturing = capturer.capture((source) async {
          sources.add(source);
          return 'tracks of $source';
        });
        await pumpEventQueue();
        expect(sources, isEmpty, reason: 'nothing is captured before the pick');

        portal.shares.single.answer(ScreenCastPick.ready);
        final capture = await capturing;

        expect(capture.tracks, 'tracks of source-1');
        expect(capture.share, same(portal.shares.single));
        expect(portal.shares.single.closes, 0);
      },
    );

    test('each capture asks the portal for a share of its own', () async {
      for (var i = 0; i < 2; i++) {
        final capturing = capturer.capture((source) async => source);
        portal.shares.last.answer(ScreenCastPick.ready);
        await capturing;
      }

      expect(
        [for (final share in portal.shares) share.sourceId],
        ['source-1', 'source-2'],
      );
    });

    test('a user who picks nothing cancelled, which is no failure', () async {
      final capturing = capturer.capture((source) async => fail('captured'));
      portal.shares.single.answer(ScreenCastPick.cancelled);

      await expectLater(capturing, throwsA(isA<ScreenShareCancelled>()));
    });

    test('a portal that fails is a failure', () async {
      final capturing = capturer.capture((source) async => fail('captured'));
      portal.shares.single.answer(ScreenCastPick.failed);

      await expectLater(capturing, throwsA(isA<ScreenCastFailed>()));
    });

    test('a system that does not let the app record is told apart', () async {
      final capturing = capturer.capture((source) async => fail('captured'));
      portal.shares.single.answer(ScreenCastPick.denied);

      await expectLater(capturing, throwsA(isA<ScreenShareDenied>()));
    });

    test('fails where there is no portal to ask', () async {
      await expectLater(
        ScreenCastCapturer(null).capture((source) async => source),
        throwsA(isA<ScreenCastFailed>()),
      );
    });

    test('giving up closes the question the user has not answered', () async {
      final capturing = capturer.capture((source) async => fail('captured'));
      final cancelled = expectLater(
        capturing,
        throwsA(isA<ScreenShareCancelled>()),
      );
      await pumpEventQueue();

      capturer.giveUp();

      expect(portal.shares.single.closes, 1);
      await cancelled;
    });

    test('asking again closes the question before', () async {
      final first = capturer.capture((source) async => fail('captured'));
      final cancelled = expectLater(
        first,
        throwsA(isA<ScreenShareCancelled>()),
      );
      final second = capturer.capture((source) async => source);

      expect(portal.shares.first.closes, 1);
      await cancelled;
      portal.shares.last.answer(ScreenCastPick.ready);
      expect((await second).tracks, 'source-2');
      expect(portal.shares.last.closes, 0);
    });

    test('giving up leaves a share alone once it was captured', () async {
      final capturing = capturer.capture((source) async => source);
      portal.shares.single.answer(ScreenCastPick.ready);
      await capturing;

      capturer.giveUp();

      expect(portal.shares.single.closes, 0);
    });

    test('giving up closes a share that is still being captured', () async {
      final captured = Completer<String>();
      final capturing = capturer.capture((source) => captured.future);
      portal.shares.single.answer(ScreenCastPick.ready);
      await pumpEventQueue();

      capturer.giveUp();

      expect(portal.shares.single.closes, 1);
      captured.complete('late');
      expect((await capturing).tracks, 'late');
    });

    test('a share that cannot be captured is closed', () async {
      final capturing = capturer.capture<String>(
        (source) async => throw StateError('no capturer'),
      );
      final failed = expectLater(capturing, throwsStateError);
      portal.shares.single.answer(ScreenCastPick.ready);

      await failed;
      expect(portal.shares.single.closes, 1);
    });
  });

  group('room share', () {
    late _FakePortal portal;
    late List<String> log;
    late RoomScreenShare<String> share;
    late List<ScreenCastEnd> lost;
    Completer<void>? unpublishing;
    Future<String> capture(String source) async => 'tracks of $source';
    setUp(() {
      portal = _FakePortal();
      log = [];
      lost = [];
      unpublishing = null;
      share = RoomScreenShare<String>(
        portal: portal,
        publish: (tracks) async => log.add('publish $tracks'),
        unpublish: (tracks) async {
          log.add('unpublish $tracks');
          await unpublishing?.future;
        },
        release: (tracks) async => log.add('release $tracks'),
        onLost: lost.add,
      );
    });

    test(
      'a source the app names is shared without asking the portal',
      () async {
        await share.start(capture, source: 'window-7');

        expect(log, ['publish tracks of window-7']);
        expect(portal.shares, isEmpty);
        expect(share.sharing, isTrue);
      },
    );

    test('stopping closes the share the user picked', () async {
      final starting = share.start(capture);
      await pumpEventQueue();
      portal.shares.single.answer(ScreenCastPick.ready);
      await starting;
      expect(log, ['publish tracks of source-1']);
      expect(portal.shares.single.closes, 0);

      await share.stop();

      expect(log, [
        'publish tracks of source-1',
        'unpublish tracks of source-1',
      ]);
      expect(portal.shares.single.closes, 1);
      expect(share.sharing, isFalse);
    });

    test(
      'a user who picks nothing shares nothing, and nothing failed',
      () async {
        final starting = share.start(capture);
        await pumpEventQueue();
        portal.shares.single.answer(ScreenCastPick.cancelled);

        await starting;
        expect(log, isEmpty);
        expect(share.sharing, isFalse);
      },
    );

    test('a portal that fails fails the start', () async {
      final starting = share.start(capture);
      await pumpEventQueue();
      portal.shares.single.answer(ScreenCastPick.failed);

      await expectLater(starting, throwsA(isA<ScreenCastFailed>()));
      expect(share.sharing, isFalse);
    });

    test('a system that does not let the app record fails the start as '
        'that', () async {
      final starting = share.start(capture);
      await pumpEventQueue();
      portal.shares.single.answer(ScreenCastPick.denied);

      await expectLater(starting, throwsA(isA<ScreenShareDenied>()));
      expect(share.sharing, isFalse);
    });

    test('stopping while the portal asks closes its question', () async {
      final starting = share.start(capture);
      await pumpEventQueue();

      await share.stop();

      expect(portal.shares.single.closes, 1);
      await starting;
      expect(log, isEmpty);
    });

    test('closing while the portal asks closes its question', () async {
      final starting = share.start(capture);
      await pumpEventQueue();

      await share.close();

      expect(portal.shares.single.closes, 1);
      await starting;
      expect(log, isEmpty);
    });

    for (final (name, giveUp) in [
      ('stopping', (RoomScreenShare<String> share) => share.stop()),
      ('closing', (RoomScreenShare<String> share) => share.close()),
    ]) {
      test('$name closes a share at once while it is captured', () async {
        final captured = Completer<String>();
        final starting = share.start((source) => captured.future);
        await pumpEventQueue();
        portal.shares.single.answer(ScreenCastPick.ready);
        await pumpEventQueue();

        await giveUp(share);

        expect(portal.shares.single.closes, 1);
        expect(log, isEmpty);

        captured.complete('late');
        await starting;
        expect(log, ['release late']);
        expect(portal.shares.single.closes, 1);
        expect(share.sharing, isFalse);
      });

      test('$name closes a share at once while it is published', () async {
        final published = Completer<void>();
        final publishing = RoomScreenShare<String>(
          portal: portal,
          publish: (tracks) {
            log.add('publish $tracks');
            return published.future;
          },
          unpublish: (tracks) async => log.add('unpublish $tracks'),
          release: (tracks) async => log.add('release $tracks'),
        );
        final starting = publishing.start(capture);
        await pumpEventQueue();
        portal.shares.single.answer(ScreenCastPick.ready);
        await pumpEventQueue();
        expect(log, ['publish tracks of source-1']);

        await giveUp(publishing);

        expect(portal.shares.single.closes, 1);
        expect(log, [
          'publish tracks of source-1',
          'release tracks of source-1',
        ]);

        published.complete();
        await starting;
        expect(log, [
          'publish tracks of source-1',
          'release tracks of source-1',
          'unpublish tracks of source-1',
        ]);
        expect(portal.shares.single.closes, 1);
        expect(publishing.sharing, isFalse);
      });
    }

    test('a share given up while it is published is closed before its '
        'tracks have stopped', () async {
      final stopped = Completer<void>();
      final publishing = RoomScreenShare<String>(
        portal: portal,
        publish: (tracks) => Completer<void>().future,
        unpublish: (tracks) async {},
        release: (tracks) => stopped.future,
      );
      unawaited(publishing.start(capture));
      await pumpEventQueue();
      portal.shares.single.answer(ScreenCastPick.ready);
      await pumpEventQueue();

      final stopping = publishing.stop();

      expect(portal.shares.single.closes, 1);
      stopped.complete();
      await stopping;
    });

    test('a capture that fails after its share was given up tells nothing, '
        'and the next share is left alone', () async {
      final captured = Completer<String>();
      final first = share.start((source) => captured.future);
      await pumpEventQueue();
      portal.shares.single.answer(ScreenCastPick.ready);
      await pumpEventQueue();
      await share.stop();

      final second = share.start(capture);
      await pumpEventQueue();
      portal.shares.last.answer(ScreenCastPick.ready);
      await second;
      captured.completeError(StateError('its source is gone'));
      await first;

      expect(log, ['publish tracks of source-2']);
      expect([for (final share in portal.shares) share.closes], [1, 0]);
      expect(share.sharing, isTrue);
    });

    test('a share the system ends is taken back', () async {
      final starting = share.start(capture);
      await pumpEventQueue();
      portal.shares.single.answer(ScreenCastPick.ready);
      await starting;

      portal.shares.single.end();
      await pumpEventQueue();

      expect(log, [
        'publish tracks of source-1',
        'unpublish tracks of source-1',
      ]);
      expect(share.sharing, isFalse);
      expect(lost, isEmpty, reason: 'nothing went wrong');
    });

    for (final end in [ScreenCastEnd.denied, ScreenCastEnd.failed]) {
      test('a share the system ends as ${end.name} is taken back and told as '
          'lost once it is not sent any more', () async {
        final starting = share.start(capture);
        await pumpEventQueue();
        portal.shares.single.answer(ScreenCastPick.ready);
        await starting;
        unpublishing = Completer();

        portal.shares.single.end(end);
        await pumpEventQueue();
        expect(log.last, 'unpublish tracks of source-1');
        expect(share.sharing, isFalse);
        expect(lost, isEmpty);

        unpublishing!.complete();
        await pumpEventQueue();
        expect(lost, [end]);
      });
    }

    test(
      'a share the system ends while it is published is lost as well',
      () async {
        final publishing = Completer<void>();
        final share = RoomScreenShare<String>(
          portal: portal,
          publish: (tracks) => publishing.future,
          unpublish: (tracks) async => log.add('unpublish $tracks'),
          release: (tracks) async => log.add('release $tracks'),
          onLost: lost.add,
        );
        final starting = share.start(capture);
        await pumpEventQueue();
        portal.shares.single.answer(ScreenCastPick.ready);
        await pumpEventQueue();

        portal.shares.single.end(ScreenCastEnd.denied);
        await pumpEventQueue();
        publishing.complete();
        await starting;
        await pumpEventQueue();

        expect(log, ['unpublish tracks of source-1']);
        expect(share.sharing, isFalse);
        expect(lost, [ScreenCastEnd.denied]);
      },
    );

    test('a share the user stopped is not lost, whatever the system says of '
        'it', () async {
      final starting = share.start(capture);
      await pumpEventQueue();
      final asked = portal.shares.single..answer(ScreenCastPick.ready);
      await starting;

      asked.end(ScreenCastEnd.failed);
      await share.stop();
      await pumpEventQueue();

      expect(lost, isEmpty);
    });

    for (final (name, giveUp) in [
      ('stopped', (RoomScreenShare<String> share) => share.stop()),
      ('closed', (RoomScreenShare<String> share) => share.close()),
    ]) {
      test('a share $name while it is taken back from the system that ended '
          'it is not lost', () async {
        final starting = share.start(capture);
        await pumpEventQueue();
        portal.shares.single.answer(ScreenCastPick.ready);
        await starting;
        unpublishing = Completer();

        portal.shares.single.end(ScreenCastEnd.failed);
        await pumpEventQueue();
        final givenUp = giveUp(share);
        unpublishing!.complete();
        await givenUp;
        await pumpEventQueue();

        expect(lost, isEmpty);
      });
    }

    test(
      'a share lost after the user asked for another tells nothing',
      () async {
        final starting = share.start(capture);
        await pumpEventQueue();
        portal.shares.single.answer(ScreenCastPick.ready);
        await starting;
        unpublishing = Completer();

        portal.shares.first.end(ScreenCastEnd.failed);
        await pumpEventQueue();
        final again = share.start(capture);
        unpublishing!.complete();
        await pumpEventQueue();
        portal.shares.last.answer(ScreenCastPick.ready);
        await again;

        expect(lost, isEmpty);
        expect(share.sharing, isTrue);
      },
    );

    test('each share has a portal share of its own, closed with it', () async {
      for (var i = 0; i < 3; i++) {
        final starting = share.start(capture);
        await pumpEventQueue();
        portal.shares.last.answer(ScreenCastPick.ready);
        await starting;
        await share.stop();
      }

      expect([for (final share in portal.shares) share.closes], [1, 1, 1]);
    });
  });

  group('room share of a source the app names', () {
    late _FakeWatcher watcher;
    late List<String> log;
    late List<ScreenCastEnd> lost;
    late RoomScreenShare<String> share;
    Future<String> capture(String source) async => 'tracks of $source';
    RoomScreenShare<String> shareWith({
      Future<void> Function(String tracks)? publish,
    }) => RoomScreenShare<String>(
      portal: null,
      sources: watcher,
      publish: publish ?? (tracks) async => log.add('publish $tracks'),
      unpublish: (tracks) async => log.add('unpublish $tracks'),
      release: (tracks) async => log.add('release $tracks'),
      onLost: lost.add,
    );
    setUp(() {
      watcher = _FakeWatcher();
      log = [];
      lost = [];
      share = shareWith();
    });

    test('is watched from before it is captured', () async {
      final watched = <int>[];
      await share.start((source) async {
        watched.add(watcher.watches.length);
        return capture(source);
      }, source: 'window-7');

      expect(watched, [1]);
      expect(watcher.watches.single.source, 'window-7');
      expect(watcher.watches.single.closes, 0);
      expect(share.sharing, isTrue);
    });

    test(
      'ends, with nothing told as lost, once its source goes away',
      () async {
        await share.start(capture, source: 'window-7');

        watcher.watches.single.goAway();
        await pumpEventQueue();

        expect(log, [
          'publish tracks of window-7',
          'unpublish tracks of window-7',
        ]);
        expect(share.sharing, isFalse);
        expect(lost, isEmpty, reason: 'nothing went wrong');
      },
    );

    test('that went away while it was captured ends once it is sent', () async {
      await share.start((source) async {
        watcher.watches.single.goAway();
        return capture(source);
      }, source: 'window-7');
      await pumpEventQueue();

      expect(log, [
        'publish tracks of window-7',
        'unpublish tracks of window-7',
      ]);
      expect(share.sharing, isFalse);
    });

    test(
      'that went away while it was published ends once it is sent',
      () async {
        final publishing = Completer<void>();
        final share = shareWith(
          publish: (tracks) async {
            await publishing.future;
            log.add('publish $tracks');
          },
        );
        final starting = share.start(capture, source: 'window-7');
        await pumpEventQueue();

        watcher.watches.single.goAway();
        await pumpEventQueue();
        publishing.complete();
        await starting;
        await pumpEventQueue();

        expect(log, [
          'publish tracks of window-7',
          'unpublish tracks of window-7',
        ]);
        expect(share.sharing, isFalse);
      },
    );

    for (final (name, giveUp) in [
      ('stopping', (RoomScreenShare<String> share) => share.stop()),
      ('closing', (RoomScreenShare<String> share) => share.close()),
    ]) {
      test('$name stops watching', () async {
        await share.start(capture, source: 'window-7');

        await giveUp(share);

        expect(log.last, 'unpublish tracks of window-7');
        expect(watcher.watches.single.closes, 1);
      });
    }

    test('a source that cannot be captured is not watched any more', () async {
      await expectLater(
        share.start((_) async => throw StateError('no capture'), source: 's'),
        throwsStateError,
      );

      expect(watcher.watches.single.closes, 1);
    });

    test('a capture given up meanwhile is released and not watched any '
        'more', () async {
      final captured = Completer<String>();
      final starting = share.start((_) => captured.future, source: 'window-7');
      await pumpEventQueue();

      await share.stop();
      captured.complete('tracks of window-7');
      await starting;

      expect(log, ['release tracks of window-7']);
      expect(watcher.watches.single.closes, 1);
    });

    test('a source gone after the share was stopped ends nothing started '
        'since', () async {
      await share.start(capture, source: 'window-7');
      await share.stop();
      await share.start(capture, source: 'window-8');

      watcher.watches.first.goAway();
      await pumpEventQueue();

      expect(share.sharing, isTrue);
      expect(log.last, 'publish tracks of window-8');
    });
  });
}
