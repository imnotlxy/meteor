/// Destructive pixelation for the image editor's mosaic tool.
///
/// A [MosaicLayer] holds one averaged color per block of the source image.
/// Painting it through a mask replaces the masked source pixels with block
/// averages, so the exported bitmap no longer contains the original detail.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// Block edge in source pixels, scaled to the image so that high resolution
/// photos are pixelated as coarsely (relative to their content) as small ones.
int mosaicBlockSize(int width, int height) {
  final shortSide = math.min(width, height);
  return math.max(4, (shortSide / 40).round());
}

/// Averages every [blockSize]×[blockSize] block of a straight-alpha RGBA
/// buffer into one pixel of a `ceil(width / blockSize)` ×
/// `ceil(height / blockSize)` RGBA grid.
Uint8List pixelateRgba(Uint8List rgba, int width, int height, int blockSize) {
  final columns = (width + blockSize - 1) ~/ blockSize;
  final rows = (height + blockSize - 1) ~/ blockSize;
  final grid = Uint8List(columns * rows * 4);
  for (var row = 0; row < rows; row++) {
    final top = row * blockSize;
    final bottom = math.min(top + blockSize, height);
    for (var column = 0; column < columns; column++) {
      final left = column * blockSize;
      final right = math.min(left + blockSize, width);
      var red = 0, green = 0, blue = 0, alpha = 0;
      for (var y = top; y < bottom; y++) {
        var offset = (y * width + left) * 4;
        for (var x = left; x < right; x++) {
          red += rgba[offset];
          green += rgba[offset + 1];
          blue += rgba[offset + 2];
          alpha += rgba[offset + 3];
          offset += 4;
        }
      }
      final count = (bottom - top) * (right - left);
      final target = (row * columns + column) * 4;
      grid[target] = (red / count).round();
      grid[target + 1] = (green / count).round();
      grid[target + 2] = (blue / count).round();
      grid[target + 3] = (alpha / count).round();
    }
  }
  return grid;
}

class _PixelateRequest {
  final Uint8List rgba;
  final int width;
  final int height;
  final int blockSize;

  const _PixelateRequest(this.rgba, this.width, this.height, this.blockSize);
}

Uint8List _pixelateRequest(_PixelateRequest request) {
  return pixelateRgba(
    request.rgba,
    request.width,
    request.height,
    request.blockSize,
  );
}

/// Pixelated counterpart of a source image, used for both the live preview
/// and the exported bitmap.
class MosaicLayer {
  final ui.Image grid;
  final int width;
  final int height;
  final int blockSize;

  const MosaicLayer._({
    required this.grid,
    required this.width,
    required this.height,
    required this.blockSize,
  });

  /// Builds the layer off the UI isolate; [source] may be disposed by the
  /// caller as soon as this returns a future.
  static Future<MosaicLayer> fromImage(ui.Image source) async {
    final image = source.clone();
    final int width;
    final int height;
    final Uint8List rgba;
    try {
      width = image.width;
      height = image.height;
      final byteData = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (byteData == null) {
        throw StateError('Could not read image pixels');
      }
      rgba = byteData.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
    } finally {
      image.dispose();
    }

    final blockSize = mosaicBlockSize(width, height);
    final gridPixels = await compute(
      _pixelateRequest,
      _PixelateRequest(rgba, width, height, blockSize),
    );
    final grid = await _decodeRgba(
      gridPixels,
      (width + blockSize - 1) ~/ blockSize,
      (height + blockSize - 1) ~/ blockSize,
    );
    return MosaicLayer._(
      grid: grid,
      width: width,
      height: height,
      blockSize: blockSize,
    );
  }

  /// Paints block averages wherever [paintMask] draws opaque content, in the
  /// source image's coordinate space.
  void paintThrough(
    ui.Canvas canvas,
    void Function(ui.Canvas canvas) paintMask,
  ) {
    final bounds = ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble());
    canvas.saveLayer(bounds, ui.Paint());
    paintMask(canvas);
    canvas.drawImageRect(
      grid,
      ui.Rect.fromLTWH(0, 0, width / blockSize, height / blockSize),
      bounds,
      ui.Paint()
        ..blendMode = ui.BlendMode.srcIn
        ..filterQuality = ui.FilterQuality.none,
    );
    canvas.restore();
  }

  void dispose() {
    grid.dispose();
  }
}

Future<ui.Image> _decodeRgba(Uint8List pixels, int width, int height) {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    pixels,
    width,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}
