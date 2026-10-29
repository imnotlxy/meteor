import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/widgets/message_image_preview.dart';

void main() {
  testWidgets('a smaller cached copy does not stop a larger request', (
    tester,
  ) async {
    final requestedSizes = <int>[];
    MessageImageRepository.instance.fetcher =
        ({
          required roomId,
          required imageSource,
          required imageThumbnailSource,
          required width,
          required height,
          required original,
        }) async {
          requestedSizes.add(width);
          return Uint8List.fromList([1, 2, 3]);
        };

    Future<void> pumpPreview(double extent) => tester.pumpWidget(
      MaterialApp(
        home: MessageImagePreview(
          roomId: '!r:localhost',
          imageSource: '{"url":"mxc://localhost/shared"}',
          imageThumbnailSource: null,
          blurhash: null,
          width: extent,
          height: extent,
          borderRadius: BorderRadius.zero,
        ),
      ),
    );

    await pumpPreview(20);
    await tester.pump();
    await pumpPreview(200);
    await tester.pump();
    await pumpPreview(100);
    await tester.pump();

    expect(requestedSizes, [20, 200]);
    await tester.pumpWidget(const SizedBox());
  });
}
