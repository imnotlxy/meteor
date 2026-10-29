import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/image_mosaic.dart';

const _width = 64;
const _height = 48;

Uint8List _noisePixels() {
  final pixels = Uint8List(_width * _height * 4);
  for (var y = 0; y < _height; y++) {
    for (var x = 0; x < _width; x++) {
      final offset = (y * _width + x) * 4;
      pixels[offset] = (x * 37 + y * 11) % 256;
      pixels[offset + 1] = (x * 13 + y * 53) % 256;
      pixels[offset + 2] = (x * y * 7) % 256;
      pixels[offset + 3] = 255;
    }
  }
  return pixels;
}

Future<ui.Image> _imageFromPixels(
  Uint8List pixels,
  int width,
  int height,
) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
  final descriptor = ui.ImageDescriptor.raw(
    buffer,
    width: width,
    height: height,
    pixelFormat: ui.PixelFormat.rgba8888,
  );
  final codec = await descriptor.instantiateCodec();
  final frame = await codec.getNextFrame();
  codec.dispose();
  descriptor.dispose();
  buffer.dispose();
  return frame.image;
}

Future<Uint8List> _readPixels(ui.Image image) async {
  final data = await image.toByteData(
    format: ui.ImageByteFormat.rawStraightRgba,
  );
  return data!.buffer.asUint8List();
}

List<int> _pixelAt(Uint8List pixels, int width, int x, int y) {
  final offset = (y * width + x) * 4;
  return pixels.sublist(offset, offset + 4);
}

void main() {
  test('block size follows the short side of the image', () {
    expect(mosaicBlockSize(4000, 3000), 75);
    expect(mosaicBlockSize(3000, 4000), 75);
    expect(mosaicBlockSize(1280, 720), 18);
    expect(mosaicBlockSize(64, 48), 4);
  });

  test('pixelateRgba averages full and partial edge blocks', () {
    final pixels = Uint8List.fromList(<int>[
      // Row 0: (0,0,0,255) (100,0,0,255) | (10,20,30,255)
      0, 0, 0, 255, 100, 0, 0, 255, 10, 20, 30, 255,
      // Row 1: (0,200,0,255) (100,200,40,255) | (30,40,50,255)
      0, 200, 0, 255, 100, 200, 40, 255, 30, 40, 50, 255,
    ]);

    final grid = pixelateRgba(pixels, 3, 2, 2);

    expect(grid, <int>[50, 100, 10, 255, 20, 30, 40, 255]);
  });

  testWidgets('masked area is replaced by uniform block averages', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final original = _noisePixels();
      final source = await _imageFromPixels(original, _width, _height);
      final layer = await MosaicLayer.fromImage(source);
      expect(layer.blockSize, 4);

      const masked = ui.Rect.fromLTRB(8, 8, 40, 32);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawImage(source, ui.Offset.zero, ui.Paint());
      layer.paintThrough(canvas, (maskCanvas) {
        maskCanvas.drawRect(masked, ui.Paint());
      });
      final composed = await recorder.endRecording().toImage(_width, _height);
      final result = await _readPixels(composed);
      final expectedGrid = pixelateRgba(original, _width, _height, 4);
      const columns = _width ~/ 4;

      for (var y = 0; y < _height; y++) {
        for (var x = 0; x < _width; x++) {
          final actual = _pixelAt(result, _width, x, y);
          if (masked.contains(ui.Offset(x + 0.5, y + 0.5))) {
            expect(
              actual,
              _pixelAt(expectedGrid, columns, x ~/ 4, y ~/ 4),
              reason: 'pixel ($x, $y) should be its block average',
            );
          } else {
            expect(
              actual,
              _pixelAt(original, _width, x, y),
              reason: 'pixel ($x, $y) outside the mask should be untouched',
            );
          }
        }
      }

      var unchangedInside = 0;
      for (var y = 8; y < 32; y++) {
        for (var x = 8; x < 40; x++) {
          final before = _pixelAt(original, _width, x, y);
          final after = _pixelAt(result, _width, x, y);
          if (listEquals(before, after)) {
            unchangedInside++;
          }
        }
      }
      expect(unchangedInside, lessThan(8));

      composed.dispose();
      layer.dispose();
      source.dispose();
    });
  });
}
