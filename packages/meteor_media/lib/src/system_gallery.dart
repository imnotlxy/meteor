import 'package:flutter/services.dart';

/// Why an image could not be saved to the photo library.
enum GallerySaveError {
  /// The platform was not handed image bytes.
  invalidImage,

  /// The user has not allowed the app to add to the photo library.
  permissionDenied,

  /// The photo library would not take the image.
  failed,
}

class GallerySaveException implements Exception {
  final GallerySaveError error;

  /// The platform's own explanation, not meant for the user.
  final String? message;

  const GallerySaveException(this.error, [this.message]);

  @override
  String toString() => 'GallerySaveException(${error.name}, $message)';
}

/// Saves images to the photo library: MediaStore's Pictures/Meteor on
/// Android and the Photos library on iOS. Other platforms have no
/// implementation.
abstract final class SystemGallery {
  static const MethodChannel _channel = MethodChannel('meteor/image_saver');

  /// Throws [GallerySaveException], or [MissingPluginException] on a
  /// platform without a photo library.
  static Future<void> savePng(Uint8List bytes) async {
    try {
      await _channel.invokeMethod<bool>('savePngToGallery', bytes);
    } on PlatformException catch (error) {
      throw GallerySaveException(_errorOf(error.code), error.message);
    }
  }

  static GallerySaveError _errorOf(String code) => switch (code) {
    'invalid_image' => GallerySaveError.invalidImage,
    'permission_denied' => GallerySaveError.permissionDenied,
    _ => GallerySaveError.failed,
  };
}
