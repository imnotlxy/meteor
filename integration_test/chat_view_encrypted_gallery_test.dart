import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';

import 'support/attachment_picking.dart';
import 'support/scenario.dart';

Uint8List _solidImage(int red) {
  final image = img.Image(width: 64, height: 64)
    ..clear(img.ColorRgb8(red, 30, 60));
  return img.encodePng(image);
}

int _hiddenThumbnails() => find
    .byType(GalleryThumbnail)
    .evaluate()
    .where((thumbnail) => isGalleryThumbnailHidden(thumbnail.renderObject!))
    .length;

void main() {
  scenario('an encrypted image opens out of its bubble and closes into it', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Vault', invite: [me]);
    await friend.enableEncryption(room);
    await me.join(room);
    final directory = await Directory.systemTemp.createTemp('e2e-gallery');
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/secret.png';
    await File(path).writeAsBytes(_solidImage(160));
    FileSelectorPlatform.instance = PickedFiles(path, mimeType: 'image/png');

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Vault'));
    await pickAttachment(app);
    await sendAndWaitForClose(app);
    await app.waitFor(find.byType(ImageMessageContent));

    await app.tap(find.byType(ImageMessageContent));
    await app.waitFor(find.byTooltip('Share'));
    expect(_hiddenThumbnails(), 1);
    await app.shot('encrypted-gallery');

    await app.tap(
      find.descendant(
        of: find.byType(ImageGalleryPage),
        matching: find.byTooltip('Back'),
      ),
    );
    await app.waitUntil(
      'the gallery to have shrunk back into the bubble',
      () => find.byType(ImageGalleryPage).evaluate().isEmpty,
    );
    expect(_hiddenThumbnails(), 0);
  });
}
