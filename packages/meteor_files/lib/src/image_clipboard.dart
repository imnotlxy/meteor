import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor_plugin_support/meteor_plugin_support.dart';

import 'native_clipboard.dart';

/// Why an image could not be put on the clipboard.
enum ImageClipboardError {
  /// The bytes are not an image Flutter can decode.
  undecodable,

  /// The platform refused to take the clipboard over.
  unavailable,

  /// Another app held the clipboard, which only Windows lets one do. Nothing
  /// was copied, and nothing needs saying: the user can just try again.
  busy,
}

typedef ImageClipboardException = PlatformCallException<ImageClipboardError>;

/// Puts images on the system clipboard, as PNG, which every app that takes
/// pasted images reads, and also in their own format, so that e.g. a GIF
/// stays animated where it can. Linux, macOS, Windows, Android and iOS have
/// an implementation; elsewhere [isSupported] is false and nothing should
/// offer to copy an image. On the desktop and on iOS the image only ever
/// exists in memory and on the clipboard. Android's clipboard only holds a
/// URI, so the image lies in the cache until the clipboard no longer offers
/// it, which the plugin checks whenever the clipboard changes or the app
/// gains focus.
class ImageClipboard {
  ImageClipboard._();

  static final ImageClipboard _platform = ImageClipboard._();
  static ImageClipboard _instance = _platform;

  static ImageClipboard get instance => _instance;

  /// Replaces [instance] with a fake; null restores the platform's.
  @visibleForTesting
  static set instanceForTesting(ImageClipboard? clipboard) =>
      _instance = clipboard ?? _platform;

  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/image_clipboard',
  );

  bool get isSupported => !kIsWeb && hasImageClipboard(defaultTargetPlatform);

  /// Copies the image in [bytes]; [mimeType] is what the message declares,
  /// used only when the bytes do not tell their format themselves.
  Future<void> write(Uint8List bytes, {String? mimeType}) async {
    final originalType = imageMimeTypeOf(bytes) ?? mimeType;
    final png = originalType == 'image/png' ? bytes : await _encodePng(bytes);
    if (NativeClipboard.active case final native?) {
      final copied = await native.copy(
        png,
        original: bytes,
        originalMimeType: originalType,
      );
      final error = switch (copied) {
        NativeCopy.done => null,
        NativeCopy.busy => ImageClipboardError.busy,
        NativeCopy.undecodable => ImageClipboardError.undecodable,
        NativeCopy.failed => ImageClipboardError.unavailable,
      };
      if (error != null) {
        throw ImageClipboardException(error);
      }
      return;
    }
    try {
      await withPlatformErrors(
        () => _channel.invokeMethod<void>('write', {
          'png': png,
          'original': bytes,
          'originalMimeType': originalType,
        }),
        (code) => code == 'undecodable'
            ? ImageClipboardError.undecodable
            : ImageClipboardError.unavailable,
      );
    } on MissingPluginException {
      throw const ImageClipboardException(ImageClipboardError.unavailable);
    }
  }

  /// The first frame of an animation is what apps that only read PNG get.
  static Future<Uint8List> _encodePng(Uint8List bytes) async {
    final ui.Codec codec;
    try {
      codec = await ui.instantiateImageCodec(bytes);
    } on Exception {
      throw const ImageClipboardException(ImageClipboardError.undecodable);
    }
    try {
      final frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      frame.image.dispose();
      if (data == null) {
        throw const ImageClipboardException(ImageClipboardError.undecodable);
      }
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } on Exception catch (error) {
      if (error is ImageClipboardException) rethrow;
      throw const ImageClipboardException(ImageClipboardError.undecodable);
    } finally {
      codec.dispose();
    }
  }
}

/// Whether [platform] has an image clipboard here.
@visibleForTesting
bool hasImageClipboard(TargetPlatform platform) => switch (platform) {
  TargetPlatform.linux ||
  TargetPlatform.macOS ||
  TargetPlatform.windows ||
  TargetPlatform.android ||
  TargetPlatform.iOS => true,
  TargetPlatform.fuchsia => false,
};

/// The image format [bytes] start with, for the formats chat images come in.
@visibleForTesting
String? imageMimeTypeOf(Uint8List bytes) {
  bool startsWith(List<int> prefix, [int offset = 0]) {
    if (bytes.length < offset + prefix.length) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (bytes[offset + i] != prefix[i]) return false;
    }
    return true;
  }

  if (startsWith(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) {
    return 'image/png';
  }
  if (startsWith(const [0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (startsWith('GIF8'.codeUnits)) return 'image/gif';
  if (startsWith('RIFF'.codeUnits) && startsWith('WEBP'.codeUnits, 8)) {
    return 'image/webp';
  }
  if (startsWith('BM'.codeUnits)) return 'image/bmp';
  return null;
}
