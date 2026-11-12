import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/silent_native.dart';

typedef _Fetch = ({String key, bool refetch, Completer<Uint8List?> result});

void main() {
  final cache = MediaByteCache.instance;
  const key = 'test|image';
  late List<_Fetch> fetches;
  late List<void Function()> cancels;

  setUp(() {
    cache.clear();
    fetches = [];
    cancels = [];
  });

  tearDown(() {
    for (final cancel in cancels) {
      cancel();
    }
  });

  Future<void> request(
    int longSide, {
    String key = key,
    bool retryIfFailed = false,
    bool Function(Uint8List bytes)? coversEverySize,
  }) => cache.request(
    key,
    longSide: longSide,
    retryIfFailed: retryIfFailed,
    coversEverySize: coversEverySize,
    fetch: ({required refetch}) {
      final result = Completer<Uint8List?>();
      fetches.add((key: key, refetch: refetch, result: result));
      return result.future;
    },
  );

  void watch(String key) => cancels.add(cache.watch(key, () {}).cancel);

  Iterable<_Fetch> fetchesOf(String key) =>
      fetches.where((fetch) => fetch.key == key);

  Future<void> fail({
    String key = key,
    HubErrorCode code = HubErrorCode.network,
  }) async {
    unawaited(request(64, key: key));
    fetches.last.result.completeError(HubException('failed', code: code));
    await pumpEventQueue();
  }

  Future<void> succeed(String key) async {
    unawaited(request(64, key: key));
    fetches.last.result.complete(Uint8List(1));
    await pumpEventQueue();
  }

  test('a thumbnail never serves a larger request', () async {
    unawaited(request(32));
    fetches.single.result.complete(Uint8List(1));
    await pumpEventQueue();

    expect(cache.cachedBytesFor(key, minLongSide: 32), isNotNull);
    expect(cache.cachedBytesFor(key, minLongSide: 128), isNull);
    unawaited(request(128));
    expect(fetches, hasLength(2));
  });

  test('bytes that scale without loss serve every size', () async {
    unawaited(request(32, coversEverySize: (bytes) => true));
    fetches.single.result.complete(Uint8List(1));
    await pumpEventQueue();

    expect(cache.cachedBytesFor(key, minLongSide: 1024), isNotNull);
    unawaited(request(1024));
    expect(fetches, hasLength(1));
  });

  test('a failed key says what it failed with until it loads again', () async {
    await fail(code: HubErrorCode.tooLarge);
    expect(cache.failureOf(key), HubErrorCode.tooLarge);

    unawaited(request(64, retryIfFailed: true));
    expect(cache.failureOf(key), isNull);
    fetches.last.result.complete(Uint8List(1));
    await pumpEventQueue();
    expect(cache.failureOf(key), isNull);
  });

  test('a failed key waits for a retry instead of downloading again', () async {
    await fail();
    expect(cache.isUnavailable(key), isTrue);

    unawaited(request(64));
    expect(fetches, hasLength(1));

    unawaited(request(64, retryIfFailed: true));
    expect(fetches, hasLength(2));
    expect(cache.isUnavailable(key), isFalse);
  });

  test('a retry downloads failed keys on screen again', () async {
    watch(key);
    await fail();
    var notified = 0;
    cancels.add(cache.watch(key, () => notified++).cancel);

    cache.retryFailed();

    expect(fetchesOf(key), hasLength(2));
    expect(notified, 1);
    expect(cache.isUnavailable(key), isFalse);
  });

  test('a retry leaves keys off screen to download when next shown', () async {
    await fail();

    cache.retryFailed();

    expect(fetches, hasLength(1));
    expect(cache.isUnavailable(key), isFalse);
    unawaited(request(64));
    expect(fetches, hasLength(2));
  });

  test('failures that will not pass wait for the user to ask again', () async {
    watch(key);
    await fail(code: HubErrorCode.notFound);

    cache.retryFailed();
    await succeed('other|image');

    expect(fetchesOf(key), hasLength(1));
    expect(cache.isUnavailable(key), isTrue);
    unawaited(request(64, retryIfFailed: true));
    expect(fetchesOf(key), hasLength(2));
  });

  test('another download getting through retries earlier failures', () async {
    watch(key);
    await fail();
    expect(cache.isUnavailable(key), isTrue);

    await succeed('other|image');

    expect(fetchesOf(key), hasLength(2));
    expect(cache.isUnavailable(key), isFalse);
  });

  test('a download that started before a failure does not retry it', () async {
    watch(key);
    unawaited(request(64, key: 'slow|image'));
    final slow = fetches.last;
    await fail();

    slow.result.complete(Uint8List(1));
    await pumpEventQueue();

    expect(fetchesOf(key), hasLength(1));
    expect(cache.isUnavailable(key), isTrue);
  });

  test('retries alongside each other do not keep retrying a failure', () async {
    watch(key);
    watch('second|image');
    await fail();
    await fail(key: 'second|image');

    await succeed('other|image');
    final retries = fetches.skip(3).toList();
    expect(retries.map((fetch) => fetch.key), [key, 'second|image']);

    retries[0].result.completeError(const HubException('still down'));
    await pumpEventQueue();
    retries[1].result.complete(Uint8List(1));
    await pumpEventQueue();

    expect(fetchesOf(key), hasLength(2));
    expect(cache.isUnavailable(key), isTrue);
  });

  test('recovering retries only a few downloads at a time', () async {
    final keys = [
      for (
        var index = 0;
        index < MediaByteCache.maxConcurrentRetries + 2;
        index++
      )
        'image|$index',
    ];
    for (final key in keys) {
      watch(key);
      await fail(key: key);
    }
    fetches.clear();

    cache.retryFailed();
    expect(fetches, hasLength(MediaByteCache.maxConcurrentRetries));

    fetches.first.result.completeError(const HubException('still down'));
    await pumpEventQueue();
    expect(fetches, hasLength(MediaByteCache.maxConcurrentRetries + 1));
  });

  test('a queued retry is dropped once its image leaves the screen', () async {
    final keys = [
      for (var index = 0; index <= MediaByteCache.maxConcurrentRetries; index++)
        'image|$index',
    ];
    final subscriptions = [for (final key in keys) cache.watch(key, () {})];
    for (final key in keys) {
      await fail(key: key);
    }
    fetches.clear();
    cache.retryFailed();
    subscriptions.last.cancel();

    fetches.first.result.complete(Uint8List(1));
    await pumpEventQueue();

    expect(fetchesOf(keys.last), isEmpty);
    expect(cache.isUnavailable(keys.last), isFalse);
    for (final subscription in subscriptions) {
      subscription.cancel();
    }
  });

  test('failures of images off screen are remembered up to a bound', () async {
    for (
      var index = 0;
      index < MediaByteCache.maxUnwatchedFailures + 8;
      index++
    ) {
      await fail(key: 'image|$index', code: HubErrorCode.notFound);
    }

    expect(cache.failureCountForTesting, MediaByteCache.maxUnwatchedFailures);
    expect(cache.isUnavailable('image|0'), isFalse);
    expect(
      cache.isUnavailable('image|${MediaByteCache.maxUnwatchedFailures}'),
      isTrue,
    );
  });

  test('asking again replaces a copy that did not decode', () async {
    unawaited(request(64));
    final corrupt = Uint8List(1);
    fetches.single.result.complete(corrupt);
    await pumpEventQueue();
    cache.markUndecodable(key, corrupt);

    unawaited(request(64));
    expect(fetches, hasLength(1));

    unawaited(request(64, retryIfFailed: true));
    expect(fetches, hasLength(2));
    expect(fetches.last.refetch, isTrue);
    expect(cache.bestAvailableBytesFor(key), isNull);
  });

  group('once started', () {
    late SyncEventsNative native;

    setUp(() {
      native = SyncEventsNative();
      MeteorNative.instanceForTesting = native;
      cache.start();
    });

    tearDown(() {
      cache.stop();
      MeteorNative.instanceForTesting = null;
    });

    test('retries failed keys when sync recovers', () async {
      native.emitSyncState('idle');
      await pumpEventQueue();
      await fail();

      native.emitSyncState('connecting');
      await pumpEventQueue();
      expect(cache.isUnavailable(key), isTrue);

      native.emitSyncState('updating');
      native.emitSyncState('idle');
      await pumpEventQueue();
      expect(cache.isUnavailable(key), isFalse);
    });

    test('ignores sync staying idle', () async {
      native.emitSyncState('idle');
      await pumpEventQueue();
      await fail();

      native.emitSyncState('idle');
      await pumpEventQueue();
      expect(cache.isUnavailable(key), isTrue);
    });
  });
}
