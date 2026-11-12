import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/widgets/avatar.dart';

void main() {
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
