import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'support/scenario.dart';

Uint8List _solidImage(int red) {
  final image = img.Image(width: 320, height: 240)
    ..clear(img.ColorRgb8(red, 30, 60));
  return img.encodePng(image);
}

const _unstableType = 'io.element.msc4278.media_preview_config';

String _mediaId(String mxcUri) => Uri.parse(mxcUri).pathSegments.last;

void main() {
  scenario('under private rooms only, an image in a public room waits for a '
      'tap before it is fetched', (scenario) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    final friend = await homeserver.register('friend');
    final square = await friend.createRoom('Square', isPublic: true);
    await me.join(square);
    await friend.sendText(square, 'Welcome to the square');

    bool fetched(String mxcUri) => homeserver.requests
        .fromApp(method: 'GET')
        .any((request) => request.path.endsWith('/${_mediaId(mxcUri)}'));

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(find.text('Square'));
    await app.tap(find.byTooltip('Settings'));
    await app.tap(find.text('Media previews'));
    await app.tap(find.text('In private rooms'));
    await app.waitUntil(
      'the setting in the account data on the server',
      () async =>
          (await me.accountData(_unstableType))?['media_previews'] == 'private',
    );
    await app.shot('settings');
    await app.tap(find.byTooltip('Back').last);
    await app.tap(find.byTooltip('Back').last);

    // Sent after the setting reached the server, so that the sync bringing
    // them brings the setting too, if no earlier one did.
    final theirs = await friend.uploadMedia(
      _solidImage(200),
      contentType: 'image/png',
    );
    await friend.sendImage(
      square,
      theirs,
      fileName: 'theirs.png',
      width: 320,
      height: 240,
    );
    final mine = await me.uploadMedia(
      _solidImage(90),
      contentType: 'image/png',
    );
    await me.sendImage(
      square,
      mine,
      fileName: 'mine.png',
      width: 320,
      height: 240,
    );
    // The user's own image always shows, and the room list asks for it once
    // that sync is in.
    await app.waitUntil('the user\'s own image', () => fetched(mine));

    await app.tap(find.text('Square'));
    await app.waitFor(find.text('Show image'));
    await app.settle();
    await app.shot('placeholder');
    expect(fetched(theirs), isFalse);

    await app.tap(find.text('Show image'));
    await app.waitUntil('their image', () => fetched(theirs));
    expect(find.text('Show image'), findsNothing);
    await app.settle();
    await app.shot('revealed');
  });
}
