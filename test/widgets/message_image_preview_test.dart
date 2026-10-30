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

  testWidgets('reports a failed picture until its bytes arrive', (
    tester,
  ) async {
    final repository = MessageImageRepository.instance;
    const roomId = '!r:localhost';
    const source = '{"url":"mxc://localhost/failing"}';
    final key = repository.buildKey(roomId, source);
    var now = DateTime(2026);
    Uint8List? nextResult;
    repository.clear();
    repository.now = () => now;
    repository.fetcher = ({
      required roomId,
      required imageSource,
      required imageThumbnailSource,
      required width,
      required height,
      required original,
    }) async => nextResult;
    final reports = <bool>[];

    await tester.pumpWidget(
      MessageImageFailureBuilder(
        roomId: roomId,
        imageSource: source,
        builder: (context, hasFailed) {
          reports.add(hasFailed);
          return const SizedBox();
        },
      ),
    );
    expect(reports.last, isFalse);

    await repository.request(
      roomId: roomId,
      imageSource: source,
      imageThumbnailSource: null,
      width: 20,
      height: 20,
    );
    await tester.pump();
    expect(repository.isUnavailable(key), isTrue);
    expect(reports.last, isTrue);

    now = now.add(MessageImageRepository.retryDelay);
    nextResult = Uint8List.fromList([1, 2, 3]);
    await repository.request(
      roomId: roomId,
      imageSource: source,
      imageThumbnailSource: null,
      width: 20,
      height: 20,
    );
    await tester.pump();
    expect(reports.last, isFalse);

    repository.clear();
    repository.now = DateTime.now;
    await tester.pumpWidget(const SizedBox());
  });
}
