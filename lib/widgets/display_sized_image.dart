import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// Decodes image bytes no larger than a box of [width]×[height] physical
/// pixels needs when painted with [fit], and never larger than they are.
/// Unlike [ResizeImage] with [ResizeImagePolicy.fit], an image that covers
/// its box keeps enough pixels along its shorter side. Every frame of an
/// animation is decoded at that size, so a large GIF costs what its box
/// shows rather than what was sent.
@immutable
class DisplaySizedImage extends ImageProvider<DisplaySizedImage> {
  final Uint8List bytes;
  final int width;
  final int height;
  final BoxFit fit;

  const DisplaySizedImage(
    this.bytes, {
    required this.width,
    required this.height,
    required this.fit,
  });

  /// The size to decode an image of [intrinsic] pixels at.
  @visibleForTesting
  static ({int width, int height}) targetSize({
    required ({int width, int height}) intrinsic,
    required ({int width, int height}) box,
    required BoxFit fit,
  }) {
    final widthScale = box.width / intrinsic.width;
    final heightScale = box.height / intrinsic.height;
    final scale = switch (fit) {
      BoxFit.cover || BoxFit.fill => math.max(widthScale, heightScale),
      BoxFit.fitWidth => widthScale,
      BoxFit.fitHeight => heightScale,
      BoxFit.contain || BoxFit.scaleDown => math.min(widthScale, heightScale),
      BoxFit.none => 1.0,
    };
    if (scale >= 1) {
      return intrinsic;
    }
    return (
      width: math.max(1, (intrinsic.width * scale).ceil()),
      height: math.max(1, (intrinsic.height * scale).ceil()),
    );
  }

  @override
  Future<DisplaySizedImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<DisplaySizedImage>(this);

  @override
  ImageStreamCompleter loadImage(
    DisplaySizedImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(
    codec: _decode(decode),
    scale: 1,
    debugLabel: 'DisplaySizedImage(${describeIdentity(bytes)} $width×$height)',
  );

  Future<ui.Codec> _decode(ImageDecoderCallback decode) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    return decode(
      buffer,
      getTargetSize: (intrinsicWidth, intrinsicHeight) {
        final size = targetSize(
          intrinsic: (width: intrinsicWidth, height: intrinsicHeight),
          box: (width: width, height: height),
          fit: fit,
        );
        return ui.TargetImageSize(width: size.width, height: size.height);
      },
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DisplaySizedImage &&
      identical(other.bytes, bytes) &&
      other.width == width &&
      other.height == height &&
      other.fit == fit;

  @override
  int get hashCode => Object.hash(identityHashCode(bytes), width, height, fit);
}

/// The first frame of the image in the file at [path], decoded like
/// [DisplaySizedImage] without reading the file on the UI isolate. For images
/// that stay in the background, which is why an animation stands still.
@immutable
class DisplaySizedStillFile extends ImageProvider<DisplaySizedStillFile> {
  final String path;
  final int width;
  final int height;
  final BoxFit fit;

  const DisplaySizedStillFile(
    this.path, {
    required this.width,
    required this.height,
    required this.fit,
  });

  @override
  Future<DisplaySizedStillFile> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<DisplaySizedStillFile>(this);

  @override
  ImageStreamCompleter loadImage(
    DisplaySizedStillFile key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(_firstFrame(decode));

  Future<ImageInfo> _firstFrame(ImageDecoderCallback decode) async {
    final buffer = await ui.ImmutableBuffer.fromFilePath(path);
    final codec = await decode(
      buffer,
      getTargetSize: (intrinsicWidth, intrinsicHeight) {
        final size = DisplaySizedImage.targetSize(
          intrinsic: (width: intrinsicWidth, height: intrinsicHeight),
          box: (width: width, height: height),
          fit: fit,
        );
        return ui.TargetImageSize(width: size.width, height: size.height);
      },
    );
    try {
      final frame = await codec.getNextFrame();
      return ImageInfo(image: frame.image);
    } finally {
      codec.dispose();
    }
  }

  @override
  bool operator ==(Object other) =>
      other is DisplaySizedStillFile &&
      other.path == path &&
      other.width == width &&
      other.height == height &&
      other.fit == fit;

  @override
  int get hashCode => Object.hash(path, width, height, fit);
}
