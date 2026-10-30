import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/avatar.dart';

void main() {
  testWidgets('an avatar shown larger fetches a larger copy once', (
    tester,
  ) async {
    final requestedSizes = <int>[];
    Avatar.clearCache();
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
}
