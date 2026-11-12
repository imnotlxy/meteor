import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/media_byte_cache.dart';

import 'support/scenario.dart';

Uint8List _solidImage(int red) {
  final image = img.Image(width: 64, height: 64)
    ..clear(img.ColorRgb8(red, 30, 60));
  return img.encodePng(image);
}

Finder _tileOf(String fileName) => find.byWidgetPredicate(
  (widget) =>
      widget is Semantics && widget.properties.label == 'Image $fileName',
);

int _hiddenThumbnails() => find
    .byType(GalleryThumbnail)
    .evaluate()
    .where((thumbnail) => isGalleryThumbnailHidden(thumbnail.renderObject!))
    .length;

void main() {
  scenario('the room media grid opens its images in the gallery', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Archive', invite: [me]);
    await me.join(room);
    final avatarUrl = await friend.uploadMedia(
      _solidImage(90),
      contentType: 'image/png',
    );
    await friend.setRoomAvatar(room, avatarUrl);
    for (final (name, red) in [('first.png', 200), ('second.png', 120)]) {
      final url = await friend.uploadMedia(
        _solidImage(red),
        contentType: 'image/png',
      );
      await friend.sendImage(room, url, fileName: name, width: 64, height: 64);
    }

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitUntil(
      'the avatar of the room',
      () =>
          MediaByteCache.instance.bestAvailableBytesFor(
            avatarCacheKey(room, avatarUrl),
          ) !=
          null,
    );
    await app.tap(find.text('Archive'));
    await app.tap(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.text('Archive'),
      ),
    );
    await app.tap(find.text('Media'));
    await app.waitFor(_tileOf('first.png'));
    await app.waitFor(_tileOf('second.png'));
    await app.shot('room-media');

    await app.tap(_tileOf('first.png'));
    await app.waitFor(find.byTooltip('Share'));
    await app.shot('gallery');

    await app.tap(
      find.descendant(
        of: find.byType(ImageGalleryPage),
        matching: find.byTooltip('Back'),
      ),
    );
    await app.waitUntil(
      'the gallery to have shrunk back into the grid',
      () => find.byType(ImageGalleryPage).evaluate().isEmpty,
    );
    await app.waitUntil('every thumbnail to be painted again', () {
      return _hiddenThumbnails() == 0;
    });
    await app.tap(_tileOf('second.png'));
    await app.waitFor(find.byTooltip('Share'));
  });
}
