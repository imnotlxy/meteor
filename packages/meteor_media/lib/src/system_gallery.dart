import 'package:flutter/services.dart';
import 'package:meteor_plugin_support/meteor_plugin_support.dart';

/// Why an image could not be saved to the photo library.
enum GallerySaveError {
  /// The platform was not handed image bytes.
  invalidImage,

  /// The user has not allowed the app to add to the photo library.
  permissionDenied,

  /// The photo library would not take the image.
  failed,
}

typedef GallerySaveException = PlatformCallException<GallerySaveError>;

/// Saves images to the photo library: MediaStore's Pictures/Meteor on
/// Android and the Photos library on iOS. Other platforms have no
/// implementation.
abstract final class SystemGallery {
  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/image_saver',
  );

  /// Throws [GallerySaveException], or [MissingPluginException] on a
  /// platform without a photo library.
  static Future<void> savePng(Uint8List bytes) async {
    await withPlatformErrors(
      () => _channel.invokeMethod<bool>('savePngToGallery', bytes),
      _errorOf,
    );
  }

  static GallerySaveError _errorOf(String code) => switch (code) {
    'invalid_image' => GallerySaveError.invalidImage,
    'permission_denied' => GallerySaveError.permissionDenied,
    _ => GallerySaveError.failed,
  };
}
