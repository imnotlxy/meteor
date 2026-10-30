import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:meteor/services/avatar_crop.dart';

/// Left half red, right half blue.
img.Image _halves(int width, int height, {int alpha = 255}) {
  final image = img.Image(width: width, height: height, numChannels: 4);
  for (final pixel in image) {
    final isLeft = pixel.x < width / 2;
    pixel.setRgba(isLeft ? 255 : 0, 0, isLeft ? 0 : 255, alpha);
  }
  return image;
}

img.Image _decode(CroppedAvatar avatar) {
  final image = img.decodeImage(avatar.bytes);
  if (image == null) fail('the cropped avatar does not decode');
  return image;
}

void _expectBlue(img.Image image) {
  for (final point in [(0, 0), (image.width - 1, image.height - 1)]) {
    final pixel = image.getPixel(point.$1, point.$2);
    expect(pixel.r, lessThan(40), reason: 'red at $point');
    expect(pixel.b, greaterThan(215), reason: 'blue at $point');
  }
}

Future<CroppedAvatar> _crop(Uint8List bytes, AvatarCropRegion region) async {
  final cropped = await cropAvatar(bytes, region);
  if (cropped == null) fail('the crop failed');
  return cropped;
}

/// A GIF of [canvasWidth]×[height] whose only frame is [frame] placed
/// [frameLeft] pixels from the left, leaving the rest of the canvas empty.
Uint8List _gifWithPartialFrame(
  img.Image frame,
  int canvasWidth,
  int frameLeft,
) {
  final bytes = Uint8List.fromList(img.encodeGif(frame));
  final data = ByteData.sublistView(bytes);
  data.setUint16(6, canvasWidth, Endian.little);
  var offset = 13;
  final packed = bytes[10];
  if (packed & 0x80 != 0) offset += 3 * (1 << ((packed & 0x07) + 1));
  while (bytes[offset] == 0x21) {
    offset += 2;
    while (bytes[offset] != 0) {
      offset += bytes[offset] + 1;
    }
    offset++;
  }
  expect(bytes[offset], 0x2C, reason: 'image descriptor');
  data.setUint16(offset + 1, frameLeft, Endian.little);
  return bytes;
}

void main() {
  test('keeps the chosen square of an opaque image as a JPEG', () async {
    final bytes = img.encodePng(_halves(200, 100));

    final cropped = await _crop(
      bytes,
      const AvatarCropRegion(left: 0.5, top: 0, width: 0.5, height: 1),
    );

    expect(cropped.contentType, 'image/jpeg');
    final image = _decode(cropped);
    expect((image.width, image.height), (100, 100));
    _expectBlue(image);
  });

  test('scales large crops down to the avatar size', () async {
    final bytes = img.encodeJpg(_halves(3000, 2000));

    final cropped = await _crop(
      bytes,
      const AvatarCropRegion(left: 0, top: 0, width: 2 / 3, height: 1),
    );

    final image = _decode(cropped);
    expect((image.width, image.height), (1024, 1024));
  });

  test('keeps transparency as a PNG', () async {
    final bytes = img.encodePng(_halves(64, 64, alpha: 128));

    final cropped = await _crop(
      bytes,
      const AvatarCropRegion(left: 0, top: 0, width: 1, height: 1),
    );

    expect(cropped.contentType, 'image/png');
    expect(_decode(cropped).getPixel(10, 10).a, 128);
  });

  test('crops the image the way its EXIF orientation shows it', () async {
    // Rotated a quarter turn clockwise for display, the red left half ends
    // up on top.
    final source = _halves(80, 40)..exif.imageIfd.orientation = 6;
    final bytes = img.encodeJpg(source);

    final cropped = await _crop(
      bytes,
      const AvatarCropRegion(left: 0, top: 0.5, width: 1, height: 0.5),
    );

    final image = _decode(cropped);
    expect((image.width, image.height), (40, 40));
    _expectBlue(image);
  });

  test('drops the camera metadata', () async {
    final source = _halves(40, 40)
      ..exif.imageIfd['Make'] = img.IfdValueAscii('Camera')
      ..exif.gpsIfd['GPSLatitudeRef'] = img.IfdValueAscii('N');
    final bytes = img.encodeJpg(source);
    expect(img.decodeJpgExif(bytes)?.isEmpty, isFalse);

    final cropped = await _crop(
      bytes,
      const AvatarCropRegion(left: 0, top: 0, width: 1, height: 1),
    );

    expect(img.decodeJpgExif(cropped.bytes)?.isEmpty ?? true, isTrue);
  });

  test('an animated image keeps its first frame', () async {
    final animation = _halves(40, 40)
      ..addFrame(img.Image(width: 40, height: 40, numChannels: 4));
    final bytes = img.encodeGif(animation);

    final cropped = await _crop(
      bytes,
      const AvatarCropRegion(left: 0, top: 0, width: 1, height: 1),
    );

    final image = _decode(cropped);
    expect(image.numFrames, 1);
    expect(image.getPixel(35, 20).b, greaterThan(215));
  });

  test('a region past the edge is pulled back inside the image', () async {
    final bytes = img.encodePng(_halves(200, 100));

    final cropped = await _crop(
      bytes,
      const AvatarCropRegion(left: 0.8, top: 0.2, width: 0.5, height: 1),
    );

    final image = _decode(cropped);
    expect((image.width, image.height), (100, 100));
    _expectBlue(image);
  });

  test('an unreadable image yields nothing', () async {
    expect(
      await cropAvatar(
        Uint8List.fromList([0xFF, 0xD8, 0xFF, 1, 2, 3]),
        const AvatarCropRegion(left: 0, top: 0, width: 1, height: 1),
      ),
      isNull,
    );
  });

  test(
    'a first frame smaller than the canvas is cropped on the canvas',
    () async {
      // Blue on the right half only, as the preview shows it.
      final frame = img.Image(width: 20, height: 40, numChannels: 4);
      for (final pixel in frame) {
        pixel.setRgba(0, 0, 255, 255);
      }
      final bytes = _gifWithPartialFrame(frame, 40, 20);

      final cropped = await _crop(
        bytes,
        const AvatarCropRegion(left: 0, top: 0, width: 1, height: 1),
      );

      final image = _decode(cropped);
      expect((image.width, image.height), (40, 40));
      expect(image.getPixel(35, 20).b, greaterThan(215));
      expect(image.getPixel(5, 20).b, lessThan(40));
    },
  );
}
