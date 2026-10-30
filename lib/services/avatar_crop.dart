import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

/// Longest side of an uploaded avatar. Clients show avatars far smaller, so
/// anything beyond this is upload time and storage nobody sees.
const int maxAvatarDimension = 1024;

/// The square part of an image to keep, as fractions of the image's width
/// and height after its EXIF orientation is applied, so the same region can
/// be found in the preview and in the full image.
@immutable
class AvatarCropRegion {
  final double left;
  final double top;
  final double width;
  final double height;

  const AvatarCropRegion({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  @override
  bool operator ==(Object other) =>
      other is AvatarCropRegion &&
      other.left == left &&
      other.top == top &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(left, top, width, height);

  @override
  String toString() => 'AvatarCropRegion($left, $top, $width, $height)';
}

/// A cropped avatar, ready for the usual size and format checks.
class CroppedAvatar {
  final Uint8List bytes;
  final String contentType;

  const CroppedAvatar({required this.bytes, required this.contentType});
}

/// Crops [bytes] to [region]. Returns `null` when the image cannot be
/// decoded.
///
/// The engine decodes, as for the crop preview, so both see the same picture:
/// EXIF orientation applied, and an animation's first frame (all it keeps)
/// drawn on its whole canvas. It also decodes only the pixels the avatar
/// needs, so a photo of many megapixels never sits in memory at full size.
/// Encoding runs off the UI isolate.
Future<CroppedAvatar?> cropAvatar(
  Uint8List bytes,
  AvatarCropRegion region,
) async {
  final ui.Image image;
  try {
    image = await _decodeFor(bytes, region);
  } on Exception {
    return null;
  }
  final ByteData? rgba;
  final int outputSide;
  try {
    final side = (region.width * image.width)
        .round()
        .clamp(1, math.min(image.width, image.height))
        .toInt();
    final x = (region.left * image.width)
        .round()
        .clamp(0, image.width - side)
        .toInt();
    final y = (region.top * image.height)
        .round()
        .clamp(0, image.height - side)
        .toInt();
    outputSide = math.min(side, maxAvatarDimension);

    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
      image,
      ui.Rect.fromLTWH(
        x.toDouble(),
        y.toDouble(),
        side.toDouble(),
        side.toDouble(),
      ),
      ui.Rect.fromLTWH(0, 0, outputSide.toDouble(), outputSide.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.medium,
    );
    final picture = recorder.endRecording();
    final cropped = await picture.toImage(outputSide, outputSide);
    picture.dispose();
    try {
      rgba = await cropped.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
    } finally {
      cropped.dispose();
    }
  } finally {
    image.dispose();
  }
  if (rgba == null) return null;
  return compute(_encode, (rgba.buffer.asUint8List(), outputSide));
}

/// Pixels beyond which a crop is decoded smaller than the avatar would allow,
/// about 64 MB as RGBA. Only a deep zoom into a huge photo comes near it.
const int _maxDecodedPixels = 4096 * 4096;

Future<ui.Image> _decodeFor(Uint8List bytes, AvatarCropRegion region) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  final codec = await ui.instantiateImageCodecWithSize(
    buffer,
    getTargetSize: (width, height) {
      // Either product is the crop side when width and height are the
      // displayed ones; the larger is safe should orientation swap them.
      final cropSide = math.max(region.width * width, region.height * height);
      final scale = math.min(
        math.min(1.0, maxAvatarDimension / cropSide),
        math.sqrt(_maxDecodedPixels / (width * height)),
      );
      return ui.TargetImageSize(
        width: math.max(1, (width * scale).round()),
        height: math.max(1, (height * scale).round()),
      );
    },
  );
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

/// A freshly built image carries no metadata, so nothing like the location a
/// photo was taken travels with a picture everyone in the room can download.
CroppedAvatar _encode((Uint8List, int) request) {
  final (rgba, side) = request;
  final image = img.Image.fromBytes(
    width: side,
    height: side,
    bytes: rgba.buffer,
    bytesOffset: rgba.offsetInBytes,
    numChannels: 4,
  );
  // Photos stay small as JPEG; transparency needs PNG.
  if (_isOpaque(image)) {
    return CroppedAvatar(
      bytes: img.encodeJpg(image, quality: 90),
      contentType: 'image/jpeg',
    );
  }
  return CroppedAvatar(bytes: img.encodePng(image), contentType: 'image/png');
}

bool _isOpaque(img.Image image) {
  for (final pixel in image) {
    if (pixel.a < pixel.maxChannelValue) return false;
  }
  return true;
}
