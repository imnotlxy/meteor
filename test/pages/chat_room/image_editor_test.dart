import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    const Rect.fromLTWH(0, 0, 8, 8),
    Paint()..color = const Color(0xFF3366CC),
  );
  final image = await recorder.endRecording().toImage(8, 8);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

void main() {
  VoidCallback? rotate(WidgetTester tester) => tester
      .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.rotate_right))
      .onPressed;

  testWidgets('nothing can be edited while the image is being exported', (
    tester,
  ) async {
    final bytes = (await tester.runAsync(_png))!;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: imageEditorPageForTesting(bytes: bytes),
      ),
    );
    // Decoding runs on the engine, outside the fake clock.
    for (var i = 0; i < 100 && rotate(tester) == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(rotate(tester), isNotNull);

    await tester.tap(find.text('Done'));
    await tester.pump();

    expect(rotate(tester), isNull);
  });
}
