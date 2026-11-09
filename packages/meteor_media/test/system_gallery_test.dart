import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_media/meteor_media.dart';

const _channel = MethodChannel('cc.lxy.meteor/image_saver');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) answer;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(_channel, (call) {
      calls.add(call);
      return answer(call);
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  test('hands the PNG bytes over as they are', () async {
    answer = (_) async => true;
    final bytes = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47]);

    await SystemGallery.savePng(bytes);

    expect(calls.single.method, 'savePngToGallery');
    expect(calls.single.arguments, bytes);
  });

  test('platform error codes become typed errors', () async {
    const expected = {
      'invalid_image': GallerySaveError.invalidImage,
      'permission_denied': GallerySaveError.permissionDenied,
      'save_failed': GallerySaveError.failed,
      'anything_else': GallerySaveError.failed,
    };
    for (final MapEntry(key: code, value: error) in expected.entries) {
      answer = (_) async =>
          throw PlatformException(code: code, message: 'because $code');
      await expectLater(
        SystemGallery.savePng(Uint8List(1)),
        throwsA(
          isA<GallerySaveException>()
              .having((e) => e.error, 'error', error)
              .having((e) => e.message, 'message', 'because $code'),
        ),
      );
    }
  });

  test(
    'a platform without a photo library is not an error of its own',
    () async {
      messenger.setMockMethodCallHandler(_channel, null);
      await expectLater(
        SystemGallery.savePng(Uint8List(1)),
        throwsA(isA<MissingPluginException>()),
      );
    },
  );
}
