import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/widgets/qr_scanner/linux_qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/media_qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

void main() {
  test('each platform with a camera plugin scans with it', () {
    for (final operatingSystem in ['android', 'ios', 'macos', 'windows']) {
      expect(
        QrCameraBackend.forOperatingSystem(operatingSystem),
        isA<MediaQrCameraBackend>(),
        reason: operatingSystem,
      );
    }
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
