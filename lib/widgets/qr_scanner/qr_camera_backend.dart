import 'dart:io';
import 'dart:ui' show Size, VoidCallback;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/linux_qr_camera_backend.dart';
import 'package:meteor/widgets/qr_scanner/media_qr_camera_backend.dart';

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

  /// Shows the system's settings where the user allows the camera, on
  /// platforms that stop asking after a refusal; null where looking again
  /// asks again.
  final VoidCallback? openAccessSettings;

  const QrCameraListing(this.cameras, {this.problem, this.openAccessSettings});
}

sealed class QrCameraEvent {
  const QrCameraEvent();
}

/// The preview shows frames of [frameSize] once its texture is turned
/// clockwise by [quarterTurns] and then, if [mirrored], flipped sideways.
/// Reported again when that changes, as when the display turns.
final class QrCameraStarted extends QrCameraEvent {
  final Size frameSize;
  final int quarterTurns;
  final bool mirrored;

  const QrCameraStarted(
    this.frameSize, {
    this.quarterTurns = 0,
    this.mirrored = false,
  });
}

/// The camera stopped for good; its session still has to be closed.
final class QrCameraFailed extends QrCameraEvent {
  final QrCameraProblem problem;

  /// Opens the system's settings, when only they give access back.
  final VoidCallback? openAccessSettings;

  const QrCameraFailed(this.problem, {this.openAccessSettings});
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

  /// Whether there is a camera to scan with, told without asking the user
  /// for access, so the app only offers scanning where it can.
  Future<bool> isCameraPresent();

  /// Stands in for the platform's backend, as scenarios do that show the
  /// scanner a code instead of a camera.
  @visibleForTesting
  static QrCameraBackend? debugOverride;

  static QrCameraBackend forPlatform() =>
      debugOverride ?? forOperatingSystem(Platform.operatingSystem);

  /// The backend for [operatingSystem], named as [Platform.operatingSystem]
  /// names it.
  @visibleForTesting
  static QrCameraBackend forOperatingSystem(String operatingSystem) =>
      switch (operatingSystem) {
        'linux' => LinuxQrCameraBackend(),
        'android' || 'ios' || 'macos' || 'windows' => MediaQrCameraBackend(),
        _ => const _NoQrCameraBackend(),
      };
}

/// Platforms whose camera backend is still to come.
class _NoQrCameraBackend implements QrCameraBackend {
  const _NoQrCameraBackend();

  @override
  QrCameraLookup listCameras() => const _NoCameras();

  @override
  Future<bool> isCameraPresent() async => false;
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

/// Whether this device can scan the other device's QR code when verifying:
/// its platform has a camera backend, and a camera is there. Never asks the
/// user for camera access.
Future<bool> canScanQrCodes() =>
    QrCameraBackend.forPlatform().isCameraPresent();
