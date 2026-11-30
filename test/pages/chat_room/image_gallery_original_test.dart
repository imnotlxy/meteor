import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/message_image_repository.dart';

import '../../support/media_previews.dart';
import '../../support/silent_native.dart';

typedef _Fetch = Future<Uint8List?> Function({required bool original});

void main() {
  showMediaPreviews();
  useSilentNative();
  const roomId = '!gallery-original:test';
  const imageSource = 'mxc://test/0';
  final repository = MessageImageRepository.instance;
  final originalFetcher = repository.fetcher;
  tearDown(() => repository.fetcher = originalFetcher);
  final key = repository.buildKey(roomId, imageSource);
  final thumbnail = Uint8List.fromList([1, 2, 3]);
  // A 1x1 PNG, since the image editor decodes what it is given.
  final originalBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
  );
  late List<bool> requestedOriginal;
  late List<bool> requestedRefetch;

  void useFetcher(_Fetch fetch) {
    repository.fetcher =
        ({
          required roomId,
          required imageSource,
          required imageThumbnailSource,
          required width,
          required height,
          required original,
          required animated,
          required refetch,
        }) {
          requestedOriginal.add(original);
          requestedRefetch.add(refetch);
          return fetch(original: original);
        };
  }

  setUp(() {
    MediaByteCache.instance.clear();
    requestedOriginal = [];
    requestedRefetch = [];
  });

  Future<void> cacheTimelineThumbnail() => repository.request(
    roomId: roomId,
    imageSource: imageSource,
    imageThumbnailSource: null,
    width: 2048,
    height: 2048,
  );

  Future<void> pumpGallery(
    WidgetTester tester, {
    List<NavigatorObserver> observers = const [],
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        navigatorObservers: observers,
        home: imageGalleryForTesting(roomId: roomId, imageCount: 1),
      ),
    );
    await tester.pump();
  }

  testWidgets('the gallery replaces a timeline thumbnail with the original', (
    tester,
  ) async {
    useFetcher(({required original}) async => thumbnail);
    await cacheTimelineThumbnail();
    await pumpGallery(tester);

    expect(requestedOriginal, [false, true]);
    expect(repository.cachedBytesFor(key, original: true), isNotNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the gallery retries a failed original once sync recovers', (
    tester,
  ) async {
    var originalAttempts = 0;
    useFetcher(({required original}) async {
      if (!original) {
        return thumbnail;
      }
      originalAttempts++;
      return originalAttempts == 1
          ? throw const HubException('offline')
          : originalBytes;
    });
    await cacheTimelineThumbnail();
    await pumpGallery(tester);
    expect(originalAttempts, 1);
    expect(repository.cachedBytesFor(key, original: true), isNull);

    await tester.pump(const Duration(minutes: 1));
    expect(originalAttempts, 1, reason: 'no timer retries on its own');

    MediaByteCache.instance.retryFailed();
    await tester.pump();

    expect(originalAttempts, 2);
    expect(repository.cachedBytesFor(key, original: true), isNotNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an original too large to load offers to save it instead', (
    tester,
  ) async {
    useFetcher(
      ({required original}) async => original
          ? throw const HubException('too large', code: HubErrorCode.tooLarge)
          : thumbnail,
    );
    await cacheTimelineThumbnail();
    await pumpGallery(tester);
    await tester.pump();

    expect(
      find.text(
        'This image is too large to show here. '
        'Save it to open it in another app.',
      ),
      findsOneWidget,
    );
    expect(find.byTooltip('Download image'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an original that failed otherwise offers no saving', (
    tester,
  ) async {
    useFetcher(
      ({required original}) async =>
          original ? throw const HubException('offline') : thumbnail,
    );
    await cacheTimelineThumbnail();
    await pumpGallery(tester);
    await tester.pump();

    expect(find.byTooltip('Download image'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('reopening an original that did not decode downloads it again', (
    tester,
  ) async {
    final corrupt = Uint8List.fromList([1, 2, 3]);
    useFetcher(({required original}) async => originalBytes);
    MediaByteCache.instance.seedForTesting(key, corrupt);
    await pumpGallery(tester);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump();
    expect(repository.isUndecodable(corrupt), isTrue);
    expect(requestedOriginal, isEmpty);

    await tester.pumpWidget(const SizedBox());
    await pumpGallery(tester);

    expect(requestedOriginal, [true]);
    expect(requestedRefetch, [true]);
    expect(repository.cachedBytesFor(key, original: true), originalBytes);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('editing waits for the original instead of the thumbnail', (
    tester,
  ) async {
    final pendingOriginal = Completer<Uint8List?>();
    useFetcher(
      ({required original}) async =>
          original ? pendingOriginal.future : thumbnail,
    );
    await cacheTimelineThumbnail();
    final pushes = _PushCounter();
    await pumpGallery(tester, observers: [pushes]);
    final initialPushes = pushes.count;

    await tester.tap(find.byTooltip('Edit'));
    await tester.pump();
    expect(pushes.count, initialPushes);
    expect(requestedOriginal.where((isOriginal) => isOriginal), isNotEmpty);

    pendingOriginal.complete(originalBytes);
    await tester.pump();
    await tester.tap(find.byTooltip('Edit'));
    await tester.pump();
    expect(pushes.count, initialPushes + 1);
    await tester.pumpWidget(const SizedBox());
  });
}

class _PushCounter extends NavigatorObserver {
  int count = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    count++;
  }
}
