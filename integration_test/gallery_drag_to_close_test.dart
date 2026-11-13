import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';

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
  scenario('dragging an image down closes the gallery into its tile', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Archive', invite: [me]);
    await me.join(room);
    final url = await friend.uploadMedia(
      _solidImage(200),
      contentType: 'image/png',
    );
    await friend.sendImage(
      room,
      url,
      fileName: 'first.png',
      width: 64,
      height: 64,
    );

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Archive'));
    await app.tap(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.text('Archive'),
      ),
    );
    await app.tap(find.text('Media'));
    await app.tap(_tileOf('first.png'));
    await app.waitFor(find.byTooltip('Share'));
    final gallery = find.byType(ImageGalleryPage);
    double scrim() => app
        .widget<ColoredBox>(
          find.descendant(of: gallery, matching: find.byType(ColoredBox)).first,
        )
        .color
        .a;
    bool isInPlace() =>
        ModalRoute.of(gallery.evaluate().single)!.animation!.isCompleted;
    await app.waitUntil('the gallery to have opened', isInPlace);
    final wholeScrim = scrim();

    await app.dragMouse(gallery, const Offset(0, 40));
    await app.waitUntil(
      'the image to have sprung back',
      () => isInPlace() && scrim() == wholeScrim,
    );
    expect(gallery, findsOneWidget, reason: 'a short drag keeps it open');

    await app.dragMouse(gallery, const Offset(0, 300));
    await app.waitUntil(
      'the gallery to have shrunk back into the grid',
      () => gallery.evaluate().isEmpty,
    );
    await app.waitUntil('every thumbnail to be painted again', () {
      return _hiddenThumbnails() == 0;
    });

    await app.tap(_tileOf('first.png'));
    await app.waitFor(find.byTooltip('Share'));
    await app.waitUntil('the gallery to have opened again', isInPlace);
    final finger = await app.press(gallery);
    await app.slide(finger, const Offset(0, 300));
    await app.release(finger);
    await app.waitUntil(
      'the gallery to have closed under the finger too',
      () => gallery.evaluate().isEmpty,
    );
  });
}
