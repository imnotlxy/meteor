import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/attachments/image_size.dart';

Future<Uint8List> _png(int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint(),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  testWidgets('reads the dimensions of an encoded image', (tester) async {
    final size = await tester.runAsync(
      () async => ImageSize.ofBytes(await _png(3, 2)),
    );

    expect(size, const ui.Size(3, 2));
  });

  testWidgets('releases the buffer of data that is not an image', (
    tester,
  ) async {
    final (size, buffer) = (await tester.runAsync(() async {
      final buffer = await ui.ImmutableBuffer.fromUint8List(
        Uint8List.fromList([1, 2, 3, 4]),
      );
      return (await ImageSize.ofBuffer(buffer), buffer);
    }))!;

    expect(size, isNull);
    expect(buffer.debugDisposed, isTrue);
  });

  testWidgets('reads nothing from a missing file', (tester) async {
    final size = await tester.runAsync(
      () => ImageSize.ofFile('/nonexistent/meteor-image-size.png'),
    );

    expect(size, isNull);
  });
}
