import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';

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

  VoidCallback? done(WidgetTester tester) => tester
      .widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text('Done'),
          matching: find.bySubtype<ButtonStyleButton>(),
        ),
      )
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

    done(tester)!();
    await tester.pump();

    expect(rotate(tester), isNull);
  });

  testWidgets(
    'going back while the image is being exported still returns the image',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final bytes = (await tester.runAsync(_png))!;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: const Scaffold(body: Text('Chat')),
        ),
      );
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      Object? editorResult;
      var editorClosed = false;
      navigator
          .push(
            MaterialPageRoute<Object?>(
              builder: (_) => imageEditorPageForTesting(bytes: bytes),
            ),
          )
          .then((result) {
            editorResult = result;
            editorClosed = true;
          });
      await tester.pump(const Duration(seconds: 1));
      bool editorReady() =>
          find.byIcon(Icons.rotate_right).evaluate().isNotEmpty &&
          rotate(tester) != null;
      for (var i = 0; i < 100 && !editorReady(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }

      done(tester)!();
      await tester.pump();
      await navigator.maybePop();
      for (var i = 0; i < 100 && !editorClosed; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }

      expect(editorClosed, isTrue);
      expect(editorResult, isNotNull);
    },
  );
}
