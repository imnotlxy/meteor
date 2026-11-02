import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/message_image_repository.dart';

import '../../support/silent_native.dart';

typedef _Fetch = Future<Uint8List?> Function({required bool original});

void main() {
  useSilentNative();
  const roomId = '!gallery-original:test';
  const imageSource = 'mxc://test/0';
  final repository = MessageImageRepository.instance;
  final key = repository.buildKey(roomId, imageSource);
  final thumbnail = Uint8List.fromList([1, 2, 3]);
  // A 1x1 PNG, since the image editor decodes what it is given.
  final originalBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
  );
  late List<bool> requestedOriginal;
  late DateTime now;

  void useFetcher(_Fetch fetch) {
    repository.fetcher =
        ({
          required roomId,
          required imageSource,
          required imageThumbnailSource,
          required width,
          required height,
          required original,
        }) {
          requestedOriginal.add(original);
          return fetch(original: original);
        };
  }

  setUp(() {
    repository.clear();
    requestedOriginal = [];
    now = DateTime(2026);
    repository.now = () => now;
  });

  tearDown(() {
    repository.now = DateTime.now;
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

  testWidgets('the gallery keeps retrying an original that failed', (
    tester,
  ) async {
    var originalAttempts = 0;
    useFetcher(({required original}) async {
      if (!original) {
        return thumbnail;
      }
      originalAttempts++;
      return originalAttempts == 1 ? null : originalBytes;
    });
    await cacheTimelineThumbnail();
    await pumpGallery(tester);
    expect(originalAttempts, 1);
    expect(repository.cachedBytesFor(key, original: true), isNull);

    now = now.add(MessageImageRepository.retryDelay);
    await tester.pump(MessageImageRepository.retryDelay);
    await tester.pump();

    expect(originalAttempts, 2);
    expect(repository.cachedBytesFor(key, original: true), isNotNull);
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
