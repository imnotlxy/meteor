import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/scenario.dart';

final _png = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGP4z8AARAwQCgAf'
  '7gP9i18U1AAAAABJRU5ErkJggg==',
);

void main() {
  // A pasted image has no file: its bytes are the one thing that crosses the
  // C boundary as a command payload, which only a real app run can show.
  scenario('an image from memory reaches the server byte for byte', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Archive', invite: [me]);
    await me.join(room);

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(find.text('Archive'));

    await Hub.sendImage(
      roomId: room,
      fileName: 'pasted.png',
      mimeType: 'image/png',
      bytes: _png,
      width: 2,
      height: 2,
      sendOriginal: true,
    );

    final event = await friend.waitForEvent(
      room,
      (event) => (event['content'] as Map)['msgtype'] == 'm.image',
    );
    final url = (event['content'] as Map)['url'] as String;
    expect(await friend.download(url), _png);

    final page = await Hub.roomMediaHistory(roomId: room, limit: 1);
    final fetched = await Hub.messageImage(
      roomId: room,
      imageSource: page.items.single.source,
      width: 2,
      height: 2,
      original: true,
    );
    expect(fetched, _png);
  });
}
