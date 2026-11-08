import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';

import 'support/scenario.dart';

void main() {
  scenario('a room link follows a join on another device', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final host = await scenario.homeserver.register('host');
    final club = await host.createRoom(
      'Book Club',
      aliasLocalPart: 'club',
      invite: [me],
    );

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(find.text('Book Club'));
    MatrixLinkRouter.instance.open(MatrixRoomLink('#club:localhost'));
    final accept = find.widgetWithText(FilledButton, 'Accept invite');
    await app.waitFor(accept);
    await app.settle();
    await app.shot('invited');

    await me.join(club);
    final open = find.widgetWithText(FilledButton, 'Open');
    await app.waitFor(open);
    await app.shot('joined-elsewhere');
    expect(accept, findsNothing);

    await app.tap(open);
    await app.waitFor(find.byType(ChatRoomPage));
    final joinsFromTheApp = scenario.homeserver.requests
        .fromApp(method: 'POST')
        .where((request) => request.path.contains('/join/'));
    expect(joinsFromTheApp, isEmpty);
  });
}
