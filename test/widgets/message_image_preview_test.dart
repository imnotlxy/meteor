import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/media_autoplay.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/display_sized_image.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import '../support/silent_native.dart';

void main() {
  final originalFetcher = MessageImageRepository.instance.fetcher;
  tearDown(() => MessageImageRepository.instance.fetcher = originalFetcher);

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
          required animated,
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
      required animated,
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
            required animated,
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
          required animated,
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

  group('a cached original', () {
    const roomId = '!r:localhost';
    const source = '{"url":"mxc://localhost/cached-gif"}';
    final originalBytes = Uint8List.fromList([7, 7, 7]);
    late List<({bool original, bool animated})> requests;

    setUp(() {
      MediaByteCache.instance.clear();
      requests = [];
      MessageImageRepository.instance.fetcher =
          ({
            required roomId,
            required imageSource,
            required imageThumbnailSource,
            required width,
            required height,
            required original,
            required animated,
            required refetch,
          }) async {
            requests.add((original: original, animated: animated));
            return originalBytes;
          };
    });

    tearDown(MediaByteCache.instance.clear);

    Future<void> cacheOriginal() async {
      await MessageImageRepository.instance.request(
        roomId: roomId,
        imageSource: source,
        imageThumbnailSource: null,
        width: 2048,
        height: 2048,
        original: true,
      );
      requests.clear();
    }

    Widget preview(TimelineImageCopy copy, {bool playsAnimation = true}) =>
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(devicePixelRatio: 2),
            child: Center(
              child: MessageImagePreview(
                roomId: roomId,
                imageSource: source,
                imageThumbnailSource: null,
                blurhash: null,
                width: 40,
                height: 30,
                borderRadius: BorderRadius.zero,
                fit: BoxFit.cover,
                copy: copy,
                playsAnimation: playsAnimation,
              ),
            ),
          ),
        );

    ({DisplaySizedImage image, bool moves}) shown(WidgetTester tester) {
      final image = find.byType(Image);
      return (
        image: tester.widget<Image>(image).image as DisplaySizedImage,
        moves: !MediaQuery.disableAnimationsOf(tester.element(image)),
      );
    }

    testWidgets('stands still at its box size in a thumbnail preview', (
      tester,
    ) async {
      await cacheOriginal();
      await tester.pumpWidget(preview(TimelineImageCopy.thumbnail));

      final (:image, :moves) = shown(tester);
      expect(identical(image.bytes, originalBytes), isTrue);
      expect((image.width, image.height, image.fit), (80, 60, BoxFit.cover));
      expect(moves, isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('moves only while an animated copy is told to play', (
      tester,
    ) async {
      await cacheOriginal();
      await tester.pumpWidget(preview(TimelineImageCopy.original));
      expect(shown(tester).moves, isTrue);
      expect(shown(tester).image.width, 80);

      await tester.pumpWidget(
        preview(TimelineImageCopy.original, playsAnimation: false),
      );
      expect(shown(tester).moves, isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a preview that fetches nothing asks for nothing', (
      tester,
    ) async {
      await tester.pumpWidget(preview(TimelineImageCopy.none));
      await tester.pump();
      expect(requests, isEmpty);
      expect(find.byType(Image), findsNothing);

      await cacheOriginal();
      await tester.pump();
      expect(shown(tester).moves, isFalse);
      expect(requests, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('display size', () {
    ({int width, int height}) target(
      int width,
      int height,
      BoxFit fit, {
      int boxWidth = 100,
      int boxHeight = 100,
    }) => DisplaySizedImage.targetSize(
      intrinsic: (width: width, height: height),
      box: (width: boxWidth, height: boxHeight),
      fit: fit,
    );

    test('a covering image keeps its shorter side as large as the box', () {
      expect(target(1000, 500, BoxFit.cover), (width: 200, height: 100));
    });

    test('a contained image fits inside the box', () {
      expect(target(1000, 500, BoxFit.contain), (width: 100, height: 50));
    });

    test('a smaller image is never scaled up', () {
      expect(target(50, 20, BoxFit.cover), (width: 50, height: 20));
    });
  });

  testWidgets('a picture that arrives under reduced motion replaces its '
      'placeholder at once', (tester) async {
    MediaByteCache.instance.clear();
    addTearDown(MediaByteCache.instance.clear);
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwAD'
      'hgGAWjR9awAAAABJRU5ErkJggg==',
    );
    MessageImageRepository.instance.fetcher = ({
      required roomId,
      required imageSource,
      required imageThumbnailSource,
      required width,
      required height,
      required original,
      required animated,
      required refetch,
    }) async => png;

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: const Center(
          child: MessageImagePreview(
            roomId: '!r:localhost',
            imageSource: '{"url":"mxc://localhost/arriving"}',
            imageThumbnailSource: null,
            blurhash: null,
            width: 20,
            height: 20,
            borderRadius: BorderRadius.zero,
          ),
        ),
      ),
    );
    expect(find.byIcon(Icons.image_outlined), findsOneWidget);

    await tester.pump();
    final image = find.byType(Image);
    await tester.runAsync(
      () => precacheImage(
        tester.widget<Image>(image).image,
        tester.element(image),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.pump();
    expect(find.byIcon(Icons.image_outlined), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
