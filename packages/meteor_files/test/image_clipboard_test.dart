import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_files/meteor_files.dart';
import 'package:meteor_files/src/native_clipboard.dart';

// A 1x1 transparent PNG.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
  '60e6kgAAAABJRU5ErkJggg==',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cc.lxy.meteor/image_clipboard');

  setUp(() => NativeClipboard.overrideForTesting(null));
  tearDown(NativeClipboard.resetForTesting);

  test('formats are told by their first bytes', () {
    expect(imageMimeTypeOf(_png), 'image/png');
    expect(
      imageMimeTypeOf(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0])),
      'image/jpeg',
    );
    expect(
      imageMimeTypeOf(Uint8List.fromList('GIF89a'.codeUnits)),
      'image/gif',
    );
    expect(
      imageMimeTypeOf(
        Uint8List.fromList('RIFF\x00\x00\x00\x00WEBPVP8 '.codeUnits),
      ),
      'image/webp',
    );
    expect(imageMimeTypeOf(Uint8List.fromList('hello'.codeUnits)), isNull);
  });

  test('a PNG is handed over as it is', () async {
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    await ImageClipboard.instance.write(_png, mimeType: 'image/jpeg');

    expect(calls.single.method, 'write');
    final arguments = calls.single.arguments as Map;
    expect(arguments['png'], _png);
    expect(arguments['originalMimeType'], 'image/png');
  });

  test('the systems with an image clipboard', () {
    for (final system in ['linux', 'macos', 'windows', 'android', 'ios']) {
      expect(hasImageClipboard(system), isTrue, reason: system);
    }
    for (final system in ['fuchsia', 'web', '']) {
      expect(hasImageClipboard(system), isFalse, reason: system);
    }
  });

  test('a PNG the platform cannot decode is reported as undecodable', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => throw PlatformException(code: 'undecodable'),
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    await expectLater(
      ImageClipboard.instance.write(_png),
      throwsA(
        isA<ImageClipboardException>().having(
          (exception) => exception.error,
          'error',
          ImageClipboardError.undecodable,
        ),
      ),
    );
  });

  test('a refused clipboard is reported by type', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => throw PlatformException(code: 'unavailable'),
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    await expectLater(
      ImageClipboard.instance.write(_png),
      throwsA(
        isA<ImageClipboardException>().having(
          (exception) => exception.error,
          'error',
          ImageClipboardError.unavailable,
        ),
      ),
    );
  });

  test('bytes that are no image are reported as undecodable', () async {
    await expectLater(
      ImageClipboard.instance.write(
        Uint8List.fromList('not an image'.codeUnits),
        mimeType: 'image/jpeg',
      ),
      throwsA(
        isA<ImageClipboardException>().having(
          (exception) => exception.error,
          'error',
          ImageClipboardError.undecodable,
        ),
      ),
    );
  });

  group('on macOS and Windows', () {
    late _FakeClipboard native;

    setUp(() {
      native = _FakeClipboard();
      NativeClipboard.overrideForTesting(native);
    });

    test('the image goes to the native clipboard as it is', () async {
      await ImageClipboard.instance.write(_png, mimeType: 'image/jpeg');

      final copy = native.copies.single;
      expect(copy.png, _png);
      expect(copy.original, _png);
      expect(copy.originalMimeType, 'image/png');
    });

    test('each outcome is reported by type', () async {
      for (final (copied, error) in [
        (NativeCopy.busy, ImageClipboardError.busy),
        (NativeCopy.undecodable, ImageClipboardError.undecodable),
        (NativeCopy.failed, ImageClipboardError.unavailable),
      ]) {
        native.outcome = copied;
        await expectLater(
          ImageClipboard.instance.write(_png),
          throwsA(
            isA<ImageClipboardException>().having(
              (exception) => exception.error,
              'error',
              error,
            ),
          ),
        );
      }
    });
  });
}

class _FakeClipboard implements NativeClipboard {
  NativeCopy outcome = NativeCopy.done;
  final copies =
      <({Uint8List png, Uint8List original, String? originalMimeType})>[];

  @override
  Future<List<Object?>> paste() => throw UnimplementedError();

  @override
  Future<NativeCopy> copy(
    Uint8List png, {
    required Uint8List original,
    required String? originalMimeType,
  }) async {
    copies.add((
      png: png,
      original: original,
      originalMimeType: originalMimeType,
    ));
    return outcome;
  }
}
