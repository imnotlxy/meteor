import 'dart:io';
import 'dart:ui' show Size;

import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/linux_qr_camera_backend.dart';

/// Why the scanner shows no picture.
enum QrCameraProblem {
  /// The user, or the system on their behalf, refused camera access.
  permissionDenied,
  noCamera,

  /// Another application, such as a call, has the camera.
  busy,

  /// This platform, or this installation, cannot use a camera at all.
  unavailable,
  failed,
}

class QrCamera {
  final String id;
  final String name;

  const QrCamera({required this.id, required this.name});
}

/// The cameras found, or why none could be looked for.
class QrCameraListing {
  final List<QrCamera> cameras;
  final QrCameraProblem? problem;

  const QrCameraListing(this.cameras, {this.problem});
}

sealed class QrCameraEvent {
  const QrCameraEvent();
}

/// The preview shows frames of [frameSize].
final class QrCameraStarted extends QrCameraEvent {
  final Size frameSize;

  const QrCameraStarted(this.frameSize);
}

/// The camera stopped for good; its session still has to be closed.
final class QrCameraFailed extends QrCameraEvent {
  final QrCameraProblem problem;

  const QrCameraFailed(this.problem);
}

/// One open camera, previewing in a texture and decoding what it sees.
abstract interface class QrCameraSession {
  int? get textureId;

  Stream<QrCameraEvent> get events;

  /// Each code once in a row.
  Stream<ScannedQrCode> get codes;

  /// Lets go of the camera, for other applications to use.
  void close();
}

/// One look for the cameras, which its cameras are opened from until it is
/// released. Releasing it before the user answered a permission prompt
/// takes the prompt back.
abstract interface class QrCameraLookup {
  /// May wait for the user to grant camera access.
  Future<QrCameraListing> get listing;

  /// Opens [camera] of [listing].
  QrCameraSession open(QrCamera camera);

  /// Lets go of what the lookup holds; open sessions keep running.
  void release();
}

/// What a platform's camera API looks like to the scanner: one backend per
/// platform, each handing its frames to the hub's [QrDecoder].
abstract interface class QrCameraBackend {
  /// May ask the user for camera access.
  QrCameraLookup listCameras();

  static QrCameraBackend forPlatform() =>
      Platform.isLinux ? LinuxQrCameraBackend() : const _NoQrCameraBackend();
}

/// Platforms whose camera backend is still to come.
class _NoQrCameraBackend implements QrCameraBackend {
  const _NoQrCameraBackend();

  @override
  QrCameraLookup listCameras() => const _NoCameras();
}

class _NoCameras implements QrCameraLookup {
  const _NoCameras();

  @override
  Future<QrCameraListing> get listing async =>
      const QrCameraListing([], problem: QrCameraProblem.unavailable);

  @override
  QrCameraSession open(QrCamera camera) =>
      throw UnsupportedError('No camera backend on this platform');

  @override
  void release() {}
}
