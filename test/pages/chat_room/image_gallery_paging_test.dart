import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';

void main() {
  const roomId = '!gallery-paging:test';

  testWidgets('an anchor the timeline no longer shows ends the gallery there, '
      'other failures do not', (tester) async {
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final repository = MessageImageRepository.instance;
    repository.seedForTesting(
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

    Future<void> tapPageButton(IconData icon) async {
      await tester.tap(find.byIcon(icon), warnIfMissed: false);
      await tester.pump();
      await tester.pump();
    }

    await tapPageButton(Icons.chevron_left);
    await tapPageButton(Icons.chevron_left);
    await tapPageButton(Icons.chevron_right);
    await tapPageButton(Icons.chevron_right);

    expect(requests, [
      RoomMediaPageDirection.older,
      RoomMediaPageDirection.newer,
      RoomMediaPageDirection.newer,
    ]);
  });
}
