import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart' show RawImage;
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:pointycastle/export.dart';

import 'support/actor.dart';
import 'support/attachment_picking.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

const _maxLongSide = 2560;
const _thumbnailLongSide = 800;

/// A camera photo held sideways: 3200x2000 pixels shown as 2000x3200, with
/// the position it was taken at.
Uint8List _cameraPhoto() {
  final photo = img.Image(width: 3200, height: 2000);
  for (final pixel in photo) {
    pixel
      ..r = pixel.x * 255 ~/ photo.width
      ..g = pixel.y * 255 ~/ photo.height
      ..b = 128;
  }
  photo.exif.imageIfd.orientation = 6;
  photo.exif.gpsIfd.setGpsLocation(latitude: 31.23, longitude: 121.47);
  return img.encodeJpg(photo);
}

void _expectNoMetadata(Uint8List bytes) {
  final exif = img.decodeJpgExif(bytes);
  expect(exif == null || exif.isEmpty, isTrue, reason: 'EXIF went out');
}

void _expectThumbnail(Map<String, Object?> info, Uint8List thumbnail) {
  final thumbnailInfo = (info['thumbnail_info'] as Map).cast<String, Object?>();
  final decoded = img.decodeJpg(thumbnail)!;
  expect(thumbnailInfo['mimetype'], 'image/jpeg');
  expect(thumbnailInfo['size'], thumbnail.length);
  expect(thumbnailInfo['w'], decoded.width);
  expect(thumbnailInfo['h'], decoded.height);
  expect(decoded.height, _thumbnailLongSide);
  expect(decoded.width, 500);
  _expectNoMetadata(thumbnail);
}

Future<void> _sendPicked(MeteorApp app, {bool original = false}) async {
  await pickAttachment(app);
  if (original) {
    await app.tap(find.text('Send original'));
  }
  await app.shot(original ? 'preview-original' : 'preview');
  await sendAndWaitForClose(app);
}

bool _isImage(Map<String, Object?> event) =>
    (event['content'] as Map)['msgtype'] == 'm.image';

/// Base64 without padding, as Matrix writes it, in either alphabet.
Uint8List _unpaddedBase64(String text) => base64.decode(
  base64.normalize(text.replaceAll('-', '+').replaceAll('_', '/')),
);

/// What a receiver gets for the encrypted media of [source], read from the
/// server rather than from the sender's cache: the stored ciphertext has to
/// match the hash in the event, and only the key in the event opens it.
Future<Uint8List> _downloadAndDecrypt(Actor receiver, String source) async {
  final file = (jsonDecode(source) as Map)['file'] as Map;
  final ciphertext = await receiver.download(file['url'] as String);
  expect(
    sha256.convert(ciphertext).bytes,
    _unpaddedBase64((file['hashes'] as Map)['sha256'] as String),
  );
  final key = _unpaddedBase64((file['key'] as Map)['k'] as String);
  final cipher = CTRStreamCipher(AESEngine())
    ..init(
      false,
      ParametersWithIV(
        KeyParameter(key),
        _unpaddedBase64(file['iv'] as String),
      ),
    );
  return cipher.process(ciphertext);
}

/// The images in the open chat that the server has acknowledged, whose
/// sources therefore are no local echoes any more.
Finder _sentPreview({required String sourceKey}) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.byWidgetPredicate(
    (widget) =>
        widget is MessageImagePreview &&
        (jsonDecode(widget.imageSource) as Map).containsKey(sourceKey) &&
        widget.imageThumbnailSource != null,
  ),
);

void main() {
  scenario('photos go out compressed, with a thumbnail and without metadata', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final plainRoom = await friend.createRoom('Darkroom', invite: [me]);
    final encryptedRoom = await friend.createRoom('Vault', invite: [me]);
    await friend.enableEncryption(encryptedRoom);
    await me.join(plainRoom);
    await me.join(encryptedRoom);

    final original = _cameraPhoto();
    final directory = await Directory.systemTemp.createTemp('e2e-photo');
    final path = '${directory.path}/holiday.jpg';
    await File(path).writeAsBytes(original);
    FileSelectorPlatform.instance = PickedFiles(path);

    final app = await scenario.launchApp(signedInAs: me);

    await app.tap(find.text('Darkroom'));
    await _sendPicked(app);
    final compressedEvent = await friend.waitForEvent(plainRoom, _isImage);
    final compressed = (compressedEvent['content'] as Map)
        .cast<String, Object?>();
    final info = (compressed['info'] as Map).cast<String, Object?>();
    expect(compressed['filename'] ?? compressed['body'], 'holiday.jpg');
    expect(info['mimetype'], 'image/jpeg');
    expect(info['h'], _maxLongSide);
    expect(info['w'], 1600);
    final sent = await friend.download(compressed['url'] as String);
    expect(sent.length, info['size']);
    expect(sent.length, lessThan(original.length));
    final decoded = img.decodeJpg(sent)!;
    expect((decoded.width, decoded.height), (1600, _maxLongSide));
    _expectNoMetadata(sent);
    _expectThumbnail(
      info,
      await friend.download(info['thumbnail_url'] as String),
    );
    await app.waitFor(_sentPreview(sourceKey: 'url'));
    await app.shot('compressed-in-timeline');

    await _sendPicked(app, original: true);
    final keptEvent = await friend.waitForEvent(
      plainRoom,
      (event) =>
          _isImage(event) && event['event_id'] != compressedEvent['event_id'],
    );
    final kept = (keptEvent['content'] as Map).cast<String, Object?>();
    final keptInfo = (kept['info'] as Map).cast<String, Object?>();
    expect(await friend.download(kept['url'] as String), original);
    expect((keptInfo['w'], keptInfo['h']), (2000, 3200));
    _expectThumbnail(
      keptInfo,
      await friend.download(keptInfo['thumbnail_url'] as String),
    );

    await app.tap(find.text('Vault'));
    await _sendPicked(app);
    await friend.waitForEvent(
      encryptedRoom,
      (event) => event['type'] == 'm.room.encrypted',
    );
    final preview = _sentPreview(sourceKey: 'file');
    await app.waitFor(preview);
    final widget = app.widget<MessageImagePreview>(preview);

    final thumbnail = await _downloadAndDecrypt(
      friend,
      widget.imageThumbnailSource!,
    );
    final decodedThumbnail = img.decodeJpg(thumbnail)!;
    expect(
      (decodedThumbnail.width, decodedThumbnail.height),
      (500, _thumbnailLongSide),
    );
    _expectNoMetadata(thumbnail);
    final full = await _downloadAndDecrypt(friend, widget.imageSource);
    final decodedFull = img.decodeJpg(full)!;
    expect((decodedFull.width, decodedFull.height), (1600, _maxLongSide));
    _expectNoMetadata(full);
    expect(thumbnail.length, lessThan(full.length));

    await app.waitFor(
      find.descendant(
        of: preview,
        matching: find.byWidgetPredicate(
          (widget) => widget is RawImage && widget.image != null,
        ),
      ),
    );
    await app.shot('encrypted-in-timeline');

    await directory.delete(recursive: true);
  });
}
