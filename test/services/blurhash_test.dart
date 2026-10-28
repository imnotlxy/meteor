import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/blurhash.dart';

const String _sampleHash = 'LEHV6nWB2yk8pyo0adR*.7kCMdnj';

void _expectPixelsNear(List<int> actual, List<int> expected) {
  expect(actual.length, expected.length);
  for (var index = 0; index < expected.length; index++) {
    expect(
      (actual[index] - expected[index]).abs(),
      lessThanOrEqualTo(1),
      reason: 'byte $index: ${actual[index]} vs ${expected[index]}',
    );
  }
}

void main() {
  group('isValidBlurhash', () {
    test('accepts a well-formed hash', () {
      expect(isValidBlurhash(_sampleHash), isTrue);
      expect(isValidBlurhash('00TI:j'), isTrue);
    });

    test('rejects truncated, padded and non-base83 hashes', () {
      expect(isValidBlurhash(''), isFalse);
      expect(isValidBlurhash('LEHV6'), isFalse);
      expect(isValidBlurhash(_sampleHash.substring(0, 27)), isFalse);
      expect(isValidBlurhash('${_sampleHash}0'), isFalse);
      expect(isValidBlurhash('LEHV6nWB2yk8pyo0adR*.7kCMdn"'), isFalse);
      expect(isValidBlurhash('LEHV6nWB2yk8pyo0adR*.7kCMdné'), isFalse);
    });
  });

  group('decodeBlurhash', () {
    // Reference pixels from the Rust `blurhash` crate used to encode on send.
    test('matches the reference decoder', () {
      _expectPixelsNear(decodeBlurhash(_sampleHash, 4, 3)!, const [
        135, 164, 178, 255, 162, 173, 177, 255, 182, 180, 172, 255, //
        160, 172, 175, 255, 124, 155, 170, 255, 148, 149, 155, 255, //
        165, 145, 135, 255, 147, 152, 155, 255, 125, 145, 155, 255, //
        145, 135, 133, 255, 164, 131, 105, 255, 148, 140, 135, 255,
      ]);
      _expectPixelsNear(decodeBlurhash(_sampleHash, 2, 2, punch: 1.5)!, const [
        126, 171, 190, 255, 195, 193, 182, 255, //
        100, 147, 168, 255, 162, 111, 77, 255,
      ]);
    });

    test('returns null for malformed input', () {
      expect(decodeBlurhash('not a hash', 4, 4), isNull);
      expect(decodeBlurhash(_sampleHash, 0, 4), isNull);
    });
  });

  group('BlurhashImageCache', () {
    late List<String> decodedHashes;
    late List<ui.Image> images;

    Future<ui.Image> fakeDecode(String hash) async {
      decodedHashes.add(hash);
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      final image = await recorder.endRecording().toImage(1, 1);
      images.add(image);
      return image;
    }

    setUp(() {
      decodedHashes = [];
      images = [];
    });

    tearDown(() {
      for (final image in images) {
        image.dispose();
      }
    });

    test('decodes each hash once and serves it synchronously after', () async {
      final cache = BlurhashImageCache(capacity: 4, decode: fakeDecode);

      expect(cache.decodedImageFor(_sampleHash), isNull);
      final first = await cache.imageFor(_sampleHash);
      final second = await cache.imageFor(_sampleHash);

      expect(first, isNotNull);
      expect(identical(first, second), isTrue);
      expect(cache.decodedImageFor(_sampleHash), same(first));
      expect(decodedHashes, [_sampleHash]);
    });

    test('evicts the least recently used hash', () async {
      final cache = BlurhashImageCache(capacity: 2, decode: fakeDecode);

      await cache.imageFor('00TI:j');
      await cache.imageFor(_sampleHash);
      cache.decodedImageFor('00TI:j');
      await cache.imageFor('00TI:k');

      expect(cache.length, 2);
      expect(cache.contains('00TI:j'), isTrue);
      expect(cache.contains(_sampleHash), isFalse);
      expect(cache.contains('00TI:k'), isTrue);
    });

    test('resolves malformed hashes to null without decoding', () async {
      final cache = BlurhashImageCache(capacity: 2, decode: fakeDecode);

      expect(await cache.imageFor('nope'), isNull);
      expect(decodedHashes, isEmpty);
    });

    test('resolves decoder failures to null', () async {
      final cache = BlurhashImageCache(
        capacity: 2,
        decode: (_) => Future<ui.Image>.error(StateError('boom')),
      );

      expect(await cache.imageFor(_sampleHash), isNull);
    });
  });
}
