import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/blurhash.dart';
import 'package:meteor/widgets/blurhash_placeholder.dart';

void main() {
  testWidgets('shows the fallback until the hash is decoded', (tester) async {
    final image = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      return recorder.endRecording().toImage(1, 1);
    });
    addTearDown(() => image!.dispose());
    final cache = BlurhashImageCache(capacity: 2, decode: (_) async => image!);

    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox.shrink(),
      ),
    );
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: BlurhashPlaceholder(
          blurhash: '00TI:j',
          fallback: const Text('loading'),
          cache: cache,
        ),
      ),
    );
    expect(find.text('loading'), findsOneWidget);

    await tester.pump();
    expect(find.text('loading'), findsNothing);
    expect(tester.widget<RawImage>(find.byType(RawImage)).image, same(image));
  });

  testWidgets('keeps the fallback for a malformed hash', (tester) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: BlurhashPlaceholder(
          blurhash: 'broken',
          fallback: const Text('fallback'),
          cache: BlurhashImageCache(capacity: 2),
        ),
      ),
    );
    // Decoding finds out that it is none, on the turn after the build.
    await tester.pump(Duration.zero);
    await tester.pump();

    expect(find.text('fallback'), findsOneWidget);
    expect(find.byType(RawImage), findsNothing);
  });
}
