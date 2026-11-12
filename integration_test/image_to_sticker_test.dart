import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import 'support/scenario.dart';

final _png = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGP4z8AARAwQCgAf'
  '7gP9i18U1AAAAABJRU5ErkJggg==',
);

const _userPack = 'im.ponies.user_emotes';

void main() {
  // A pack names its pictures by address alone, so the one an encrypted room
  // brought has to reach the server again, readable, before anyone else can
  // see the sticker made of it: only a real server shows that they can.
  scenario('a picture from an encrypted room becomes a sticker to send', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final vault = await friend.createRoom('Vault', invite: [me]);
    await friend.enableEncryption(vault);
    final lobby = await friend.createRoom('Lobby', invite: [me]);
    await me.join(vault);
    await me.join(lobby);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Vault'));
    await Hub.sendImage(
      roomId: vault,
      fileName: 'partycat.png',
      mimeType: 'image/png',
      bytes: _png,
      width: 2,
      height: 2,
      sendOriginal: true,
    );
    await friend.waitForEvent(
      vault,
      (event) => event['type'] == 'm.room.encrypted',
    );
    // The picture shows from the app's own copy until the sent event is back.
    final picture = find.descendant(
      of: find.byType(ChatRoomPage),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is MessageImagePreview &&
            (jsonDecode(widget.imageSource) as Map).containsKey('file'),
      ),
    );
    await app.waitFor(picture.hitTestable());
    final source = app.widget<MessageImagePreview>(picture).imageSource;
    final encryptedUrl = ((jsonDecode(source) as Map)['file'] as Map)['url'];

    await app.secondaryTap(picture);
    await app.tap(find.text('More'));
    await app.tap(find.text('Add to my stickers'));
    await app.waitFor(find.text('Added to your stickers'));

    final pack = await me.accountData(_userPack);
    final images = pack!['images']! as Map<String, Object?>;
    expect(images.keys, ['partycat']);
    final readableUrl = (images['partycat']! as Map)['url']! as String;
    expect(readableUrl, isNot(encryptedUrl));
    expect(await friend.download(readableUrl), _png);

    await app.tap(find.text('Lobby'));
    await app.tap(find.byTooltip('Stickers and emoji'));
    await app.tap(find.byTooltip(':partycat:'));
    final sticker = await friend.waitForEvent(
      lobby,
      (event) => event['type'] == 'm.sticker',
    );
    expect((sticker['content']! as Map)['url'], readableUrl);
  });
}
