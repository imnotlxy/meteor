import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';

import '../../support/silent_native.dart';
import '../../support/media_previews.dart';

void main() {
  showMediaPreviews();
  useSilentNative();
  const roomId = '!gallery-paging:test';

  testWidgets('a failed page holds back swipes past the edge but not the '
      'page buttons, and an anchor the timeline does not show yet is no end', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repository = MessageImageRepository.instance;
    MediaByteCache.instance.seedForTesting(
      repository.buildKey(roomId, 'mxc://test/0'),
      Uint8List.fromList(const [0]),
    );
    final requests = <RoomMediaPageDirection>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: imageGalleryForTesting(
          roomId: roomId,
          imageCount: 1,
          loadPage: ({required anchorMessageId, required direction}) async {
            requests.add(direction);
            throw HubException(
              'failed',
              code: direction == RoomMediaPageDirection.older
                  ? HubErrorCode.notFound
                  : HubErrorCode.network,
            );
          },
        ),
      ),
    );
    await tester.pump();

    Future<void> swipe(Offset offset) async {
      for (var i = 0; i < 5; i++) {
        await tester.timedDrag(
          find.byType(PageView),
          offset,
          const Duration(milliseconds: 300),
        );
        await tester.pumpAndSettle();
      }
    }

    Future<void> tapPageButton(IconData icon) async {
      await tester.tap(find.byIcon(icon), warnIfMissed: false);
      await tester.pumpAndSettle();
    }

    await swipe(const Offset(300, 0));
    expect(requests, [RoomMediaPageDirection.older]);
    await tapPageButton(Icons.chevron_left);
    expect(requests, List.filled(2, RoomMediaPageDirection.older));

    requests.clear();
    await swipe(const Offset(-300, 0));
    expect(requests, [RoomMediaPageDirection.newer]);
    await tapPageButton(Icons.chevron_right);
    expect(requests, List.filled(2, RoomMediaPageDirection.newer));
  });

  testWidgets('the page buttons turn the page at once under reduced motion', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (var i = 0; i < 3; i++) {
      MediaByteCache.instance.seedForTesting(
        MessageImageRepository.instance.buildKey(roomId, 'mxc://test/$i'),
        Uint8List.fromList(const [0]),
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: imageGalleryForTesting(
          roomId: roomId,
          imageCount: 3,
          initialIndex: 1,
          loadPage: ({required anchorMessageId, required direction}) =>
              Completer<RoomMediaPage>().future,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byIcon(Icons.chevron_right), warnIfMissed: false);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('3 / 3'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.chevron_left), warnIfMissed: false);
    await tester.pump();
    expect(find.text('2 / 3'), findsOneWidget);
  });

  group('loading further pages', () {
    final requests = <({String anchor, RoomMediaPageDirection direction})>[];

    RoomMediaItem image(String id, {bool isSpoiler = false}) => RoomMediaItem(
      messageId: id,
      imageSource: 'mxc://test/$id',
      timestamp: DateTime(2026),
      isSpoiler: isSpoiler,
    );

    RoomMediaPage page(List<String> ids, {bool reachedBoundary = false}) =>
        RoomMediaPage(
          items: [for (final id in ids) image(id)],
          reachedBoundary: reachedBoundary,
        );

    Future<void> pumpGallery(
      WidgetTester tester, {
      required int imageCount,
      required int initialIndex,
      required Future<RoomMediaPage> Function(RoomMediaPageDirection) answer,
    }) async {
      requests.clear();
      tester.view.physicalSize = const Size(1600, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final repository = MessageImageRepository.instance;
      for (final id in [
        for (var i = 0; i < imageCount; i++) '$i',
        ...['a', 'b', 'c', 'd'],
      ]) {
        MediaByteCache.instance.seedForTesting(
          repository.buildKey(roomId, 'mxc://test/$id'),
          Uint8List.fromList(const [0]),
        );
      }
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: imageGalleryForTesting(
            roomId: roomId,
            imageCount: imageCount,
            initialIndex: initialIndex,
            loadPage: ({required anchorMessageId, required direction}) {
              requests.add((anchor: anchorMessageId, direction: direction));
              return answer(direction);
            },
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> tapPageButton(WidgetTester tester, IconData icon) async {
      await tester.tap(find.byIcon(icon), warnIfMissed: false);
      await tester.pumpAndSettle();
    }

    Finder position(String text) => find.text(text);

    final isDisabled = isA<IconButton>().having(
      (button) => button.onPressed,
      'onPressed',
      isNull,
    );

    IconButton pageButton(WidgetTester tester, IconData icon) =>
        tester.widget(find.widgetWithIcon(IconButton, icon));

    testWidgets('an older page goes in front and shows its newest image', (
      tester,
    ) async {
      await pumpGallery(
        tester,
        imageCount: 2,
        initialIndex: 0,
        answer: (_) async => page(['a', 'b']),
      );

      await tapPageButton(tester, Icons.chevron_left);

      expect(requests.single.anchor, '0');
      expect(requests.single.direction, RoomMediaPageDirection.older);
      expect(position('2 / 4'), findsOneWidget);

      await tapPageButton(tester, Icons.chevron_left);
      expect(position('1 / 4'), findsOneWidget);
      await tapPageButton(tester, Icons.chevron_left);
      expect(requests.last.anchor, 'a');
    });

    testWidgets('a newer page goes behind and shows its oldest image', (
      tester,
    ) async {
      await pumpGallery(
        tester,
        imageCount: 2,
        initialIndex: 1,
        answer: (_) async => page(['a', 'b']),
      );

      await tapPageButton(tester, Icons.chevron_right);

      expect(requests.single.anchor, '1');
      expect(requests.single.direction, RoomMediaPageDirection.newer);
      expect(position('3 / 4'), findsOneWidget);

      await tapPageButton(tester, Icons.chevron_right);
      expect(position('4 / 4'), findsOneWidget);
      await tapPageButton(tester, Icons.chevron_right);
      expect(requests.last.anchor, 'b');
    });

    for (final (direction, icon, initialIndex, shown) in [
      (RoomMediaPageDirection.older, Icons.chevron_left, 0, '1 / 2'),
      (RoomMediaPageDirection.newer, Icons.chevron_right, 1, '2 / 2'),
    ]) {
      group(direction.name, () {
        testWidgets('a page at the end of the room stops asking', (
          tester,
        ) async {
          await pumpGallery(
            tester,
            imageCount: 2,
            initialIndex: initialIndex,
            answer: (_) async => page(const [], reachedBoundary: true),
          );

          await tapPageButton(tester, icon);

          expect(requests, hasLength(1));
          expect(position(shown), findsOneWidget);
          expect(pageButton(tester, icon), isDisabled);
        });

        testWidgets('an empty page short of the end stays where it is and '
            'can be asked for again', (tester) async {
          await pumpGallery(
            tester,
            imageCount: 2,
            initialIndex: initialIndex,
            answer: (_) async => page(const []),
          );

          await tapPageButton(tester, icon);
          await tapPageButton(tester, icon);

          expect(requests, hasLength(2));
          expect(position(shown), findsOneWidget);
        });

        testWidgets('images already shown are not added again', (tester) async {
          await pumpGallery(
            tester,
            imageCount: 2,
            initialIndex: initialIndex,
            answer: (_) async => page(['0', '1']),
          );

          await tapPageButton(tester, icon);

          expect(position(shown), findsOneWidget);
        });

        testWidgets('a page shows progress and is asked for only once', (
          tester,
        ) async {
          final answer = Completer<RoomMediaPage>();
          await pumpGallery(
            tester,
            imageCount: 2,
            initialIndex: initialIndex,
            answer: (_) => answer.future,
          );

          await tester.tap(find.byIcon(icon), warnIfMissed: false);
          await tester.pump();

          expect(find.byType(LinearProgressIndicator), findsOneWidget);
          expect(pageButton(tester, icon), isDisabled);

          answer.complete(page(const []));
          await tester.pumpAndSettle();

          expect(find.byType(LinearProgressIndicator), findsNothing);
          expect(requests, hasLength(1));
        });

        testWidgets('a failed page ends the progress and can be retried', (
          tester,
        ) async {
          await pumpGallery(
            tester,
            imageCount: 2,
            initialIndex: initialIndex,
            answer: (_) async => throw HubException('failed'),
          );

          await tapPageButton(tester, icon);

          expect(find.byType(LinearProgressIndicator), findsNothing);
          await tapPageButton(tester, icon);
          expect(requests, hasLength(2));
        });
      });
    }

    testWidgets('the two ends load independently of each other', (
      tester,
    ) async {
      final older = Completer<RoomMediaPage>();
      await pumpGallery(
        tester,
        imageCount: 1,
        initialIndex: 0,
        answer: (direction) async => direction == RoomMediaPageDirection.older
            ? older.future
            : page(const [], reachedBoundary: true),
      );

      await tester.tap(find.byIcon(Icons.chevron_left), warnIfMissed: false);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.chevron_right), warnIfMissed: false);
      await tester.pump();

      expect(
        requests.map((request) => request.direction),
        RoomMediaPageDirection.values,
      );
      expect(pageButton(tester, Icons.chevron_right), isDisabled);
      expect(pageButton(tester, Icons.chevron_left), isDisabled);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      older.complete(page(['a']));
      await tester.pumpAndSettle();

      expect(position('1 / 2'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });

    testWidgets('a page answered after the gallery closed is dropped', (
      tester,
    ) async {
      final answer = Completer<RoomMediaPage>();
      await pumpGallery(
        tester,
        imageCount: 1,
        initialIndex: 0,
        answer: (_) => answer.future,
      );
      await tester.tap(find.byIcon(Icons.chevron_left), warnIfMissed: false);
      await tester.pump();

      await tester.pumpWidget(const SizedBox());
      answer.complete(page(['a']));
      await tester.pump();

      expect(tester.takeException(), isNull);
    });
  });
}
