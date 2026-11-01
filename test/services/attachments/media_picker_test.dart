import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor_media/meteor_media.dart';

void main() {
  SystemMediaPicker pickerWithCamera(
    Future<CapturedMedia?> Function() camera,
  ) => SystemMediaPicker(openCamera: camera);

  test('the iOS camera hands over its capture as picked media', () async {
    final picker = pickerWithCamera(
      () async => (path: '/tmp/camera-1.jpg', mimeType: 'image/jpeg'),
    );

    expect(await picker.captureMedia(), (
      path: '/tmp/camera-1.jpg',
      mimeType: 'image/jpeg',
    ));
  });

  test('a device without a camera has no camera app to offer', () async {
    final picker = pickerWithCamera(
      () async =>
          throw const CameraCaptureException(CameraCaptureError.noCamera),
    );

    await expectLater(
      picker.captureMedia(),
      throwsA(isA<NoCameraAppException>()),
    );
  });

  test('other camera failures pass through', () async {
    final picker = pickerWithCamera(
      () async =>
          throw const CameraCaptureException(CameraCaptureError.accessDenied),
    );

    await expectLater(
      picker.captureMedia(),
      throwsA(
        isA<CameraCaptureException>().having(
          (e) => e.error,
          'error',
          CameraCaptureError.accessDenied,
        ),
      ),
    );
  });
}
