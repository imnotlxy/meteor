import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';

import '../../support/silent_native.dart';

void main() {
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
}
