import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/attachment_picking.dart';
import 'support/scenario.dart';

void main() {
  scenario('a photo that cannot be cleaned waits for the original switch', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Darkroom', invite: [me]);
    await me.join(room);

    final heic = Uint8List.fromList(
      utf8.encode('....ftypheic GPSLatitude=31.2304'),
    );
    final directory = await Directory.systemTemp.createTemp('e2e-photo');
    final path = '${directory.path}/holiday.heic';
    await File(path).writeAsBytes(heic);
    FileSelectorPlatform.instance = PickedFiles(path, mimeType: 'image/heic');

    final app = await scenario.launchApp(signedInAs: me);

    await app.tap(find.text('Darkroom'));
    await pickAttachment(app);
    await app.waitFor(find.textContaining('details cannot be removed'));
    await app.shot('metadata-notice');
    await app.tap(find.text('Send'));
    expect(find.text('Send original'), findsOneWidget, reason: 'it went out');

    await app.tap(find.text('Send original'));
    await sendAndWaitForClose(app);

    final sent = await friend.waitForEvent(
      room,
      (event) => (event['content'] as Map)['url'] != null,
    );
    final content = (sent['content'] as Map).cast<String, Object?>();
    expect(await friend.download(content['url'] as String), heic);

    await directory.delete(recursive: true);
  });
}
