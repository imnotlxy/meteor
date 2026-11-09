import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_media/meteor_media.dart';

const _channel = MethodChannel('cc.lxy.meteor/camera');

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

  test('hands over what the camera captured', () async {
    answer = (_) async => {
      'path': '/tmp/camera-1.mov',
      'mimeType': 'video/quicktime',
    };

    final captured = await SystemCamera.captureMedia();

    expect(calls.single.method, 'captureMedia');
    expect(calls.single.arguments, isNull);
    expect(captured?.path, '/tmp/camera-1.mov');
    expect(captured?.mimeType, 'video/quicktime');
  });

  test('closing the camera captures nothing', () async {
    answer = (_) async => null;
    expect(await SystemCamera.captureMedia(), isNull);
  });

  test('platform error codes become typed errors', () async {
    const expected = {
      'no_available_camera': CameraCaptureError.noCamera,
      'camera_access_denied': CameraCaptureError.accessDenied,
      'capture_in_progress': CameraCaptureError.captureInProgress,
      'camera_unavailable': CameraCaptureError.unavailable,
      'capture_failed': CameraCaptureError.failed,
      'anything_else': CameraCaptureError.failed,
    };
    for (final MapEntry(key: code, value: error) in expected.entries) {
      answer = (_) async =>
          throw PlatformException(code: code, message: 'because $code');
      await expectLater(
        SystemCamera.captureMedia(),
        throwsA(
          isA<CameraCaptureException>()
              .having((e) => e.error, 'error', error)
              .having((e) => e.message, 'message', 'because $code'),
        ),
      );
    }
  });
}
