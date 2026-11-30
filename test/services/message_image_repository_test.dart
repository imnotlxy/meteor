import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/message_image_repository.dart';

typedef _FetchCall = ({
  int width,
  bool original,
  bool animated,
  Completer<Uint8List?> result,
});

void main() {
  const roomId = '!r:localhost';
  const source = '{"url":"mxc://localhost/image"}';
  final repository = MessageImageRepository.instance;
  final originalFetcher = repository.fetcher;
  tearDown(() => repository.fetcher = originalFetcher);
  final key = repository.buildKey(roomId, source);
  late List<_FetchCall> calls;

  setUp(() {
    MediaByteCache.instance.clear();
    calls = [];
    repository.fetcher =
        ({
          required roomId,
          required imageSource,
          required imageThumbnailSource,
          required width,
          required height,
          required original,
          required animated,
          required refetch,
        }) {
          final result = Completer<Uint8List?>();
          calls.add((
            width: width,
            original: original,
            animated: animated,
            result: result,
          ));
          return result.future;
        };
  });

  Future<void> request(int extent, {bool original = false}) =>
      repository.request(
        roomId: roomId,
        imageSource: source,
        imageThumbnailSource: null,
        width: extent,
        height: extent,
        original: original,
      );

  Uint8List bytesOf(int length) => Uint8List(length);

  test(
    'retries join a slow download, whose result still fills the cache',
    () async {
      unawaited(request(100));
      unawaited(request(100));
      unawaited(request(100));
      expect(calls, hasLength(1));

      calls.single.result.complete(bytesOf(3));
      await Future<void>.delayed(Duration.zero);

      expect(repository.cachedBytesFor(key, minLongSide: 100), bytesOf(3));
      expect(calls, hasLength(1));
    },
  );

  test('a thumbnail never satisfies a request for the original', () async {
    unawaited(request(2048));
    calls.single.result.complete(bytesOf(3));
    await Future<void>.delayed(Duration.zero);

    expect(repository.cachedBytesFor(key, minLongSide: 2048), isNotNull);
    expect(repository.cachedBytesFor(key, original: true), isNull);

    unawaited(request(2048, original: true));
    expect(calls, hasLength(2));
    expect(calls.last.original, isTrue);
    calls.last.result.complete(bytesOf(5));
    await Future<void>.delayed(Duration.zero);

    expect(repository.cachedBytesFor(key, original: true), bytesOf(5));
    unawaited(request(4096));
    expect(calls, hasLength(2));
  });

  test('a smaller copy finishing late keeps the larger one', () async {
    unawaited(request(20));
    unawaited(request(200));
    expect(calls.map((call) => call.width), [20, 200]);

    calls[1].result.complete(bytesOf(200));
    await Future<void>.delayed(Duration.zero);
    calls[0].result.complete(bytesOf(20));
    await Future<void>.delayed(Duration.zero);

    expect(repository.bestAvailableBytesFor(key), bytesOf(200));
    expect(repository.isUnavailable(key), isFalse);
  });

  test('cached bytes stay within the budget except for shown images', () async {
    final shownKey = repository.buildKey(roomId, 'shown');
    final subscription = repository.watch(shownKey, () {});
    final chunk = MediaByteCache.maxCachedBytes ~/ 4;
    MediaByteCache.instance.seedForTesting(shownKey, bytesOf(chunk));
    for (var index = 0; index < 8; index++) {
      MediaByteCache.instance.seedForTesting('$roomId|$index', bytesOf(chunk));
    }

    expect(
      MediaByteCache.instance.cachedBytesTotalForTesting,
      lessThanOrEqualTo(MediaByteCache.maxCachedBytes),
    );
    expect(repository.bestAvailableBytesFor(shownKey), isNotNull);
    expect(repository.bestAvailableBytesFor('$roomId|0'), isNull);
    expect(repository.bestAvailableBytesFor('$roomId|7'), isNotNull);
    subscription.cancel();
  });

  test('releasing the last shown image trims the cache to budget', () {
    final firstKey = repository.buildKey(roomId, 'first');
    final secondKey = repository.buildKey(roomId, 'second');
    final first = repository.watch(firstKey, () {});
    final second = repository.watch(secondKey, () {});
    final chunk = MediaByteCache.maxCachedBytes * 5 ~/ 8;
    MediaByteCache.instance.seedForTesting(firstKey, bytesOf(chunk));
    MediaByteCache.instance.seedForTesting(secondKey, bytesOf(chunk));
    expect(MediaByteCache.instance.cachedBytesTotalForTesting, chunk * 2);

    first.cancel();

    expect(MediaByteCache.instance.cachedBytesTotalForTesting, chunk);
    expect(repository.bestAvailableBytesFor(firstKey), isNull);
    expect(repository.bestAvailableBytesFor(secondKey), isNotNull);
    second.cancel();
  });

  test(
    'a failed larger download leaves a smaller one in flight joinable',
    () async {
      unawaited(request(100));
      unawaited(request(2048, original: true));
      expect(calls, hasLength(2));

      calls[1].result.complete(null);
      await Future<void>.delayed(Duration.zero);

      expect(repository.isUnavailable(key), isFalse);
      unawaited(request(100));
      expect(calls, hasLength(2));

      calls[0].result.complete(null);
      await Future<void>.delayed(Duration.zero);
      expect(repository.isUnavailable(key), isTrue);
    },
  );

  test(
    'a smaller download succeeding clears a larger one\'s failure',
    () async {
      unawaited(request(100));
      unawaited(request(2048, original: true));
      calls[1].result.complete(null);
      await Future<void>.delayed(Duration.zero);
      calls[0].result.complete(bytesOf(3));
      await Future<void>.delayed(Duration.zero);

      expect(repository.isUnavailable(key), isFalse);
      expect(repository.cachedBytesFor(key, minLongSide: 100), bytesOf(3));
      unawaited(request(2048, original: true));
      expect(calls, hasLength(3));
    },
  );

  test(
    'an animated thumbnail is cached apart from the still one of its size',
    () async {
      unawaited(request(100));
      calls.single.result.complete(bytesOf(3));
      await Future<void>.delayed(Duration.zero);

      unawaited(
        repository.request(
          roomId: roomId,
          imageSource: source,
          imageThumbnailSource: null,
          width: 100,
          height: 100,
          animated: true,
        ),
      );

      expect(calls, hasLength(2));
      expect(calls.last.animated, isTrue);
      expect(calls.first.animated, isFalse);
      calls.last.result.complete(bytesOf(5));
      await Future<void>.delayed(Duration.zero);
      final animatedKey = repository.buildKey(roomId, source, animated: true);
      expect(animatedKey, isNot(key));
      expect(
        repository.cachedBytesFor(animatedKey, minLongSide: 100),
        bytesOf(5),
      );
      expect(repository.cachedBytesFor(key, minLongSide: 100), bytesOf(3));
    },
  );
}
