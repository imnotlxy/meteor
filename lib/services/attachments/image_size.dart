import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// Reads the dimensions of encoded images without decoding their pixels.
///
/// Every function returns `null` for data that is not an image it can read,
/// and releases the engine buffer it read the image into either way.
abstract final class ImageSize {
  static Future<ui.Size?> ofBytes(Uint8List bytes) async {
    final ui.ImmutableBuffer buffer;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    } catch (_) {
      return null;
    }
    return ofBuffer(buffer);
  }

  /// Reads the file into an engine buffer instead of the Dart heap, so a
  /// batch of photos is never held in Dart memory just to learn their
  /// dimensions.
  static Future<ui.Size?> ofFile(String path) async {
    final ui.ImmutableBuffer buffer;
    try {
      buffer = await ui.ImmutableBuffer.fromFilePath(path);
    } catch (_) {
      return null;
    }
    return ofBuffer(buffer);
  }

  /// Takes ownership of [buffer] and disposes it.
  @visibleForTesting
  static Future<ui.Size?> ofBuffer(ui.ImmutableBuffer buffer) async {
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final size = ui.Size(
          descriptor.width.toDouble(),
          descriptor.height.toDouble(),
        );
        return size.isEmpty ? null : size;
      } finally {
        descriptor.dispose();
      }
    } catch (_) {
      return null;
    } finally {
      buffer.dispose();
    }
  }
}
