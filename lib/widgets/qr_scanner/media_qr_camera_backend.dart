import 'dart:async';
import 'dart:ui' show VoidCallback;

import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor_media/meteor_media.dart';

/// Cameras of the `meteor_media` plugin: CameraX on Android, AVFoundation
/// on iOS and macOS, Media Foundation on Windows. The camera's own thread
/// hands its luma frames straight to the hub's decoder.
class MediaQrCameraBackend implements QrCameraBackend {
  @override
  QrCameraLookup listCameras() => _MediaLookup(ScanCameras.list());

  @override
  Future<bool> isCameraPresent() => ScanCameras.isPresent();
}

class _MediaLookup implements QrCameraLookup {
  _MediaLookup(Future<ScanCameraListing> listing)
    : listing = listing.then(
        (listing) => QrCameraListing(
          [
            for (final camera in listing.cameras)
              QrCamera(id: camera.id, name: camera.name),
          ],
          problem: switch (listing.failure) {
            null => null,
            final failure => _problem(failure),
          },
          openAccessSettings: _settingsIf(listing.askInSettings),
        ),
      );

  @override
  final Future<QrCameraListing> listing;

  /// The system's permission prompt cannot be taken back, and the cameras hold
  /// nothing until one is opened.
  @override
  void release() {}

  @override
  QrCameraSession open(QrCamera camera) {
    final decoder = QrDecoder.start();
    final handle = decoder?.handleForCamera();
    if (decoder == null || handle == null) {
      return _FailedSession();
    }
    return _MediaSession(
      ScanCameras.open(
        camera.id,
        decoder: handle.decoder.address,
        offer: handle.offer.address,
        release: handle.release.address,
        releaseDecoder: () => QrDecoder.releaseHandle(handle),
      ),
      decoder,
    );
  }
}

VoidCallback? _settingsIf(bool askInSettings) =>
    askInSettings ? () => unawaited(ScanCameras.openSettings()) : null;

QrCameraProblem _problem(ScanCameraFailure failure) => switch (failure) {
  ScanCameraFailure.permissionDenied => QrCameraProblem.permissionDenied,
  ScanCameraFailure.noCamera => QrCameraProblem.noCamera,
  ScanCameraFailure.busy => QrCameraProblem.busy,
  ScanCameraFailure.unavailable => QrCameraProblem.unavailable,
  ScanCameraFailure.failed => QrCameraProblem.failed,
};

class _MediaSession implements QrCameraSession {
  _MediaSession(this._camera, this._decoder);

  final ScanCamera _camera;
  final QrDecoder _decoder;

  @override
  int? get textureId => _camera.textureId;

  @override
  late final Stream<QrCameraEvent> events = _camera.events.map(
    (event) => switch (event) {
      ScanCameraStarted(:final size, :final quarterTurns, :final mirrored) =>
        QrCameraStarted(size, quarterTurns: quarterTurns, mirrored: mirrored),
      ScanCameraFailed(:final failure, :final askInSettings) => QrCameraFailed(
        _problem(failure),
        openAccessSettings: _settingsIf(askInSettings),
      ),
    },
  );

  @override
  Stream<ScannedQrCode> get codes => _decoder.codes;

  @override
  void close() {
    _camera.close();
    _decoder.dispose();
  }
}

/// A camera that could not be opened as there is no decoder to read it.
class _FailedSession implements QrCameraSession {
  @override
  int? get textureId => null;

  @override
  Stream<QrCameraEvent> get events =>
      Stream.value(const QrCameraFailed(QrCameraProblem.failed));

  @override
  Stream<ScannedQrCode> get codes => const Stream.empty();

  @override
  void close() {}
}
