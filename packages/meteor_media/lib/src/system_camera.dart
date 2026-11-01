import 'package:flutter/services.dart';

/// Why the system camera could not hand over a capture.
enum CameraCaptureError {
  /// The device has no camera.
  noCamera,

  /// The user has not allowed the app to use the camera.
  accessDenied,

  /// The camera is already open for an earlier capture.
  captureInProgress,

  /// There was nothing to open the camera over.
  unavailable,

  /// The camera closed without a usable photo or video.
  failed,
}

class CameraCaptureException implements Exception {
  final CameraCaptureError error;

  /// The platform's own explanation, not meant for the user.
  final String? message;

  const CameraCaptureException(this.error, [this.message]);

  @override
  String toString() => 'CameraCaptureException(${error.name}, $message)';
}

/// A photo or video the camera wrote to a temporary file.
typedef CapturedMedia = ({String path, String? mimeType});

/// Opens the iOS system camera with photo and video both allowed, so the
/// user switches between them in the camera itself. Other platforms have no
/// implementation.
abstract final class SystemCamera {
  static const MethodChannel _channel = MethodChannel('meteor/camera');

  /// Null when the user closed the camera without capturing anything.
  ///
  /// Throws [CameraCaptureException].
  static Future<CapturedMedia?> captureMedia() async {
    final Map<String, Object?>? captured;
    try {
      captured = await _channel.invokeMapMethod<String, Object?>(
        'captureMedia',
      );
    } on PlatformException catch (error) {
      throw CameraCaptureException(_errorOf(error.code), error.message);
    }
    if (captured == null) {
      return null;
    }
    return (
      path: captured['path']! as String,
      mimeType: captured['mimeType'] as String?,
    );
  }

  static CameraCaptureError _errorOf(String code) => switch (code) {
    // The code image_picker reports too.
    'no_available_camera' => CameraCaptureError.noCamera,
    'camera_access_denied' => CameraCaptureError.accessDenied,
    'capture_in_progress' => CameraCaptureError.captureInProgress,
    'camera_unavailable' => CameraCaptureError.unavailable,
    _ => CameraCaptureError.failed,
  };
}
