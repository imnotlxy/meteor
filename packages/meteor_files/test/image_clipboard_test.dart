import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_files/meteor_files.dart';

// A 1x1 transparent PNG.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
  '60e6kgAAAABJRU5ErkJggg==',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cc.lxy.meteor/image_clipboard');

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
    for (final platform in TargetPlatform.values) {
      expect(
        hasImageClipboard(platform),
        platform == TargetPlatform.linux || platform == TargetPlatform.android,
        reason: platform.name,
      );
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
}
