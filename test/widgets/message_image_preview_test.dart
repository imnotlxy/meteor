import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import '../support/silent_native.dart';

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
          required refetch,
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
    Uint8List? nextResult;
    MediaByteCache.instance.clear();
    repository.fetcher = ({
      required roomId,
      required imageSource,
      required imageThumbnailSource,
      required width,
      required height,
      required original,
      required refetch,
    }) async => nextResult ?? (throw const HubException('offline'));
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

    nextResult = Uint8List.fromList([1, 2, 3]);
    MediaByteCache.instance.retryFailed();
    await repository.request(
      roomId: roomId,
      imageSource: source,
      imageThumbnailSource: null,
      width: 20,
      height: 20,
    );
    await tester.pump();
    expect(reports.last, isFalse);

    MediaByteCache.instance.clear();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a broken picture loads again once sync recovers, not on a timer',
    (tester) async {
      final native = SyncEventsNative();
      MeteorNative.instanceForTesting = native;
      MediaByteCache.instance
        ..clear()
        ..start();
      addTearDown(() {
        MediaByteCache.instance
          ..stop()
          ..clear();
        MeteorNative.instanceForTesting = null;
      });
      var fetches = 0;
      Uint8List? nextResult;
      MessageImageRepository.instance.fetcher =
          ({
            required roomId,
            required imageSource,
            required imageThumbnailSource,
            required width,
            required height,
            required original,
            required refetch,
          }) async {
            fetches++;
            return nextResult ?? (throw const HubException('offline'));
          };

      await tester.pumpWidget(
        const MaterialApp(
          home: MessageImagePreview(
            roomId: '!r:localhost',
            imageSource: '{"url":"mxc://localhost/offline"}',
            imageThumbnailSource: null,
            blurhash: null,
            width: 40,
            height: 40,
            borderRadius: BorderRadius.zero,
          ),
        ),
      );
      await tester.pump();
      expect(fetches, 1);
      expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);

      await tester.pump(const Duration(minutes: 1));
      expect(fetches, 1);

      nextResult = Uint8List.fromList([1, 2, 3]);
      native.emitSyncState('connecting');
      native.emitSyncState('idle');
      await tester.pump();
      await tester.pump();

      expect(fetches, 2);
      expect(find.byIcon(Icons.broken_image_outlined), findsNothing);
      expect(find.byType(Image), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('tapping a broken sticker downloads it again', (tester) async {
    MediaByteCache.instance.clear();
    addTearDown(MediaByteCache.instance.clear);
    var fetches = 0;
    Uint8List? nextResult;
    MessageImageRepository.instance.fetcher =
        ({
          required roomId,
          required imageSource,
          required imageThumbnailSource,
          required width,
          required height,
          required original,
          required refetch,
        }) async {
          fetches++;
          return nextResult ??
              (throw const HubException(
                'missing',
                code: HubErrorCode.notFound,
              ));
        };

    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: MessageImagePreview(
            roomId: '!r:localhost',
            imageSource: '{"url":"mxc://localhost/sticker"}',
            imageThumbnailSource: null,
            blurhash: null,
            width: 40,
            height: 40,
            borderRadius: BorderRadius.zero,
            isSticker: true,
            retriesOnTap: true,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);

    MediaByteCache.instance.retryFailed();
    await tester.pump();
    expect(fetches, 1, reason: 'a missing file is not retried on its own');

    nextResult = Uint8List.fromList([1, 2, 3]);
    await tester.tap(find.byType(MessageImagePreview));
    await tester.pump();
    await tester.pump();

    expect(fetches, 2);
    expect(find.byType(Image), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
