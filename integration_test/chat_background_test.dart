import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:material_ui/material_ui.dart';

import 'support/attachment_picking.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

const _imageColor = Color(0xFFFF0000);

Future<String> _writeRedImage() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(_imageColor, BlendMode.src);
  final image = await recorder.endRecording().toImage(64, 64);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  final directory = await Directory.systemTemp.createTemp('background');
  final file = File('${directory.path}/red.png');
  await file.writeAsBytes(png!.buffer.asUint8List());
  return file.path;
}

/// Only an image without a scrim, which the scenario adjusts it to, is this red.
Future<bool> _showsImageAt(MeteorApp app, Offset point) async {
  final color = await app.colorAt(point);
  return color.r > 0.5 && color.g < 0.3 && color.b < 0.3;
}

/// A point of the timeline no message reaches, as the room holds few.
Offset _emptyTimelineSpot(MeteorApp app, Finder composer) {
  final composerTop = app.topLeftOf(composer);
  return Offset(composerTop.dx + 40, composerTop.dy - 200);
}

void main() {
  scenario('a chat background outlives the session, in its account only', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final other = await scenario.homeserver.register('other');
    await me.createRoom('Rocket lab');
    await other.createRoom('Telescope club');
    ImagePickerPlatform.instance = PickedImage(await _writeRedImage());
    final composer = find.widgetWithText(TextField, 'Write a message');

    final app = await scenario.launchApp(signedInAs: me, alsoSignedIn: [other]);
    await app.tap(find.text('Rocket lab'));
    await app.waitFor(composer);
    final spot = _emptyTimelineSpot(app, composer);
    expect(await _showsImageAt(app, spot), isFalse);

    await app.tap(find.byIcon(Icons.more_vert));
    await app.tap(find.text('Chat background'));
    await app.tap(find.text('Choose image'));
    await app.waitFor(
      find.descendant(
        of: find.byKey(const ValueKey('chat-background-image')),
        matching: find.byIcon(Icons.check_circle),
      ),
    );
    await app.dragMouse(find.byType(Slider), const Offset(-1000, 0));
    await app.tap(find.byType(BackButton));
    await app.waitFor(composer);
    await app.waitUntil('the image to show', () => _showsImageAt(app, spot));
    await app.shot('with-background');

    await app.switchTo(other);
    await app.tap(find.text('Telescope club'));
    await app.waitFor(composer);
    expect(
      await _showsImageAt(app, _emptyTimelineSpot(app, composer)),
      isFalse,
      reason: 'the other account never chose a background',
    );

    await app.switchTo(me);
    await app.tap(find.text('Rocket lab'));
    await app.waitFor(composer);
    await app.waitUntil(
      'the image to come back from disk',
      () => _showsImageAt(app, _emptyTimelineSpot(app, composer)),
    );
    await app.shot('after-session-restart');
  });
}
