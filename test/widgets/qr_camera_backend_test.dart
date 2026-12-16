import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/widgets/qr_scanner/linux_qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/media_qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

void main() {
  test('each platform scans with its own cameras', () {
    expect(
      QrCameraBackend.forOperatingSystem('android'),
      isA<MediaQrCameraBackend>(),
    );
    expect(
      QrCameraBackend.forOperatingSystem('linux'),
      isA<LinuxQrCameraBackend>(),
    );
  });

  test('a platform without one offers no scanning', () async {
    final backend = QrCameraBackend.forOperatingSystem('fuchsia');

    expect(await backend.isCameraPresent(), isFalse);
    expect(
      (await backend.listCameras().listing).problem,
      QrCameraProblem.unavailable,
    );
  });
}
