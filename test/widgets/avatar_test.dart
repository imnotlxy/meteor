import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/widgets/avatar.dart';

/// A 1×1 PNG, which decodes for real.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/'
  'iZk9HQAAAABJRU5ErkJggg==',
);

void main() {
  group('a picture coming in', () {
    late Completer<Uint8List?> fetched;

    setUp(() {
      MediaByteCache.instance.clear();
      fetched = Completer<Uint8List?>();
      Avatar.fetcherForTesting = ({
        required roomId,
        required avatarUrl,
        required width,
        required height,
      }) => fetched.future;
    });
    tearDown(MediaByteCache.instance.clear);

    Future<void> pumpAvatar(
      WidgetTester tester, {
      Key? key,
      bool reducedMotion = false,
    }) => tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            devicePixelRatio: 1,
            disableAnimations: reducedMotion,
          ),
          child: Center(
            child: Avatar(
              key: key,
              name: 'Room',
              roomId: '!r:localhost',
              avatarUrl: 'mxc://localhost/picture',
            ),
          ),
        ),
      ),
    );

    /// The circle the picture spreads in, or null when it is not spreading.
    Rect? spreadCircle(WidgetTester tester) {
      final clips = find.ancestor(
        of: find.byType(RawImage),
        matching: find.byWidgetPredicate(
          (widget) => widget is ClipPath && widget.clipper != null,
        ),
      );
      if (clips.evaluate().isEmpty) {
        return null;
      }
      return tester
          .widget<ClipPath>(clips.first)
          .clipper!
          .getClip(tester.getSize(clips.first))
          .getBounds();
    }

    /// Whether the initial is cut out where the picture spreads.
    bool initialGivesWay(WidgetTester tester) => find
        .ancestor(
          of: find.text('R'),
          matching: find.byWidgetPredicate(
            (widget) => widget is ClipPath && widget.clipper != null,
          ),
        )
        .evaluate()
        .isNotEmpty;

    /// How large the picture is drawn, relative to its size.
    double pictureScale(WidgetTester tester) {
      final transforms = find.ancestor(
        of: find.byType(RawImage),
        matching: find.byType(Transform),
      );
      if (transforms.evaluate().isEmpty) {
        return 1;
      }
      return tester.widget<Transform>(transforms.first).transform.storage[0];
    }

    /// Lets the picture arrive and be decoded, which takes real time.
    Future<void> arrive(WidgetTester tester) async {
      // The downloaded bytes reach the cache through real asynchrony.
      await tester.runAsync(() async {
        // A copy of its own, which the image cache of an earlier test has not seen.
        fetched.complete(Uint8List.fromList(_png));
        final key = avatarCacheKey('!r:localhost', 'mxc://localhost/picture');
        while (MediaByteCache.instance.bestAvailableBytesFor(key) == null) {
          await Future<void>.delayed(Duration.zero);
        }
      });
      await tester.pump();
      final image = tester.widget<Image>(find.byType(Image)).image;
      await tester.runAsync(
        () => precacheImage(image, tester.element(find.byType(Image))),
      );
      await tester.pump();
    }

    testWidgets('spreads over the initial from the middle once it is '
        'decoded', (tester) async {
      await pumpAvatar(tester);
      await tester.pump();
      expect(find.text('R'), findsOneWidget);
      expect(find.byType(Image), findsNothing);

      await arrive(tester);
      expect(find.text('R'), findsOneWidget);
      expect(spreadCircle(tester)!.width, 0);
      expect(pictureScale(tester), closeTo(1.3, 0.001));

      await tester.pump(const Duration(milliseconds: 60));
      final early = spreadCircle(tester)!;
      expect(early.center, const Offset(24, 24));
      expect(early.width / 2, inExclusiveRange(0, 24));
      expect(pictureScale(tester), inExclusiveRange(1, 1.3));
      expect(find.text('R'), findsOneWidget);
      expect(initialGivesWay(tester), isTrue);

      await tester.pump(const Duration(milliseconds: 90));
      expect(spreadCircle(tester)!.width, greaterThan(early.width));

      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 1));
      expect(spreadCircle(tester), isNull);
      expect(pictureScale(tester), 1);
      expect(find.text('R'), findsNothing);
      expect(find.byType(Image), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('ends at once when motion is reduced while it spreads', (
      tester,
    ) async {
      await pumpAvatar(tester);
      await tester.pump();
      await arrive(tester);
      await tester.pump(const Duration(milliseconds: 60));
      expect(spreadCircle(tester), isNotNull);

      await pumpAvatar(tester, reducedMotion: true);

      expect(spreadCircle(tester), isNull);
      expect(find.text('R'), findsNothing);
      expect(find.byType(Image), findsOneWidget);
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('is simply there once it is at hand, as when the list is '
        'opened again', (tester) async {
      await pumpAvatar(tester);
      await tester.pump();
      await arrive(tester);
      await tester.pump(const Duration(milliseconds: 200));

      await tester.pumpWidget(const SizedBox());
      await pumpAvatar(tester, key: const Key('again'));

      expect(find.text('R'), findsNothing);
      expect(spreadCircle(tester), isNull);
      expect(find.byType(Image), findsOneWidget);
    });

    testWidgets('does not spread when only its decoding is new, as when the '
        'decoded picture was let go of', (tester) async {
      await pumpAvatar(tester);
      await tester.pump();
      await arrive(tester);
      await tester.pump(const Duration(milliseconds: 400));

      await tester.pumpWidget(const SizedBox());
      PaintingBinding.instance.imageCache.clear();
      await pumpAvatar(tester, key: const Key('again'));
      final image = tester.widget<Image>(find.byType(Image)).image;
      await tester.runAsync(
        () => precacheImage(image, tester.element(find.byType(Image))),
      );
      await tester.pump();

      expect(spreadCircle(tester), isNull);
      expect(find.text('R'), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('takes the place of the initial at once under reduced '
        'motion', (tester) async {
      await pumpAvatar(tester, reducedMotion: true);
      await tester.pump();

      await arrive(tester);

      expect(find.text('R'), findsNothing);
      expect(find.byType(Image), findsOneWidget);
    });
  });

  testWidgets('an avatar shown larger fetches a larger copy once', (
    tester,
  ) async {
    final requestedSizes = <int>[];
    MediaByteCache.instance.clear();
    Avatar.fetcherForTesting =
        ({
          required roomId,
          required avatarUrl,
          required width,
          required height,
        }) async {
          requestedSizes.add(width);
          return Uint8List.fromList([1, 2, 3]);
        };

    Future<void> pumpAvatar(double radius) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(devicePixelRatio: 1),
            child: Avatar(
              name: 'Room',
              roomId: '!r:localhost',
              avatarUrl: 'mxc://localhost/avatar',
              radius: radius,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await pumpAvatar(16);
    await pumpAvatar(64);
    await pumpAvatar(16);
    await pumpAvatar(48);

    expect(requestedSizes, [32, 128]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an avatar too large shows the initials and is not retried', (
    tester,
  ) async {
    var fetches = 0;
    MediaByteCache.instance.clear();
    addTearDown(MediaByteCache.instance.clear);
    Avatar.fetcherForTesting =
        ({
          required roomId,
          required avatarUrl,
          required width,
          required height,
        }) async {
          fetches++;
          throw const HubException('too large', code: HubErrorCode.tooLarge);
        };

    await tester.pumpWidget(
      const MaterialApp(
        home: Avatar(
          name: 'Room',
          roomId: '!r:localhost',
          avatarUrl: 'mxc://localhost/huge-avatar',
        ),
      ),
    );
    await tester.pump();
    MediaByteCache.instance.retryFailed();
    await tester.pump();

    expect(fetches, 1);
    expect(find.byType(Image), findsNothing);
    expect(find.text('R'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a failed avatar downloads again once failures are retried', (
    tester,
  ) async {
    var fetches = 0;
    Uint8List? nextResult;
    MediaByteCache.instance.clear();
    addTearDown(MediaByteCache.instance.clear);
    Avatar.fetcherForTesting =
        ({
          required roomId,
          required avatarUrl,
          required width,
          required height,
        }) async {
          fetches++;
          return nextResult ?? (throw const HubException('offline'));
        };

    await tester.pumpWidget(
      const MaterialApp(
        home: Avatar(
          name: 'Room',
          roomId: '!r:localhost',
          avatarUrl: 'mxc://localhost/offline-avatar',
        ),
      ),
    );
    await tester.pump();
    expect(fetches, 1);
    expect(find.byType(Image), findsNothing);

    nextResult = Uint8List.fromList([1, 2, 3]);
    MediaByteCache.instance.retryFailed();
    await tester.pump();
    await tester.pump();

    expect(fetches, 2);
    expect(find.byType(Image), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a failed avatar loads once another download gets through', (
    tester,
  ) async {
    final failing = <String>{'mxc://localhost/first'};
    MediaByteCache.instance.clear();
    addTearDown(MediaByteCache.instance.clear);
    Avatar.fetcherForTesting =
        ({
          required roomId,
          required avatarUrl,
          required width,
          required height,
        }) async {
          if (failing.contains(avatarUrl)) {
            throw const HubException('offline', code: HubErrorCode.network);
          }
          return Uint8List.fromList([1, 2, 3]);
        };

    Future<void> pumpAvatars(List<String> urls) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Column(
            children: [
              for (final url in urls)
                Avatar(name: url, roomId: '!r:localhost', avatarUrl: url),
            ],
          ),
        ),
      );
      await tester.pump();
    }

    await pumpAvatars(['mxc://localhost/first']);
    expect(find.byType(Image), findsNothing);

    failing.clear();
    await pumpAvatars(['mxc://localhost/first', 'mxc://localhost/second']);
    await tester.pump();

    expect(find.byType(Image), findsNWidgets(2));
    await tester.pumpWidget(const SizedBox());
  });
}
