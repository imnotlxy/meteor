import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Digest, sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:pointycastle/export.dart' hide Digest;

import 'support/attachment_picking.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

const _plainSize = 512 << 20;
const _encryptedSize = 40 << 20;

/// Half the file: holding it whole cannot pass, while the 100 to 150 megabytes
/// a debug build of the app grows by meanwhile, whatever the file, can.
const _maxMemoryGrowth = _plainSize ~/ 2;

/// A sparse file with content at both ends and in the middle, so that bytes
/// lost or reordered on the way change its hash.
Future<File> _largeFile(Directory directory, String name, int size) async {
  final file = File('${directory.path}/$name');
  final handle = await file.open(mode: FileMode.write);
  await handle.truncate(size);
  for (final offset in [0, size ~/ 2, size - 8]) {
    await handle.setPosition(offset);
    await handle.writeFrom(utf8.encode(offset.toRadixString(16).padLeft(8)));
  }
  await handle.close();
  return file;
}

Future<void> _sendFile(MeteorApp app, File file) async {
  PickedFiles(file.path, mimeType: 'application/octet-stream').install();
  await app.tap(find.byTooltip('Attach'));
  await app.tap(find.text('File'));
  await app.waitFor(find.text('Send'));
  await app.tap(find.text('Send'));
  await app.waitUntil(
    'the preview to close',
    () => !find.text('Send').tryEvaluate(),
  );
}

/// The SHA-256 of [file], fed to the hash a few MiB at a time: about as fast
/// as hashing it whole, which the chunks of a read stream are four times
/// slower than, without holding all of it.
Future<Digest> _sha256Of(File file) async {
  final digest = _DigestSink();
  final hashing = sha256.startChunkedConversion(digest);
  final handle = await file.open();
  try {
    final buffer = Uint8List(4 << 20);
    for (
      var read = await handle.readInto(buffer);
      read > 0;
      read = await handle.readInto(buffer)
    ) {
      hashing.add(Uint8List.sublistView(buffer, 0, read));
    }
  } finally {
    await handle.close();
  }
  hashing.close();
  return digest.value!;
}

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// Base64 without padding, as Matrix writes it, in either alphabet.
Uint8List _unpaddedBase64(String text) => base64.decode(
  base64.normalize(text.replaceAll('-', '+').replaceAll('_', '/')),
);

void main() {
  scenario('large files stream to the server, whole and out of memory', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final plainRoom = await friend.createRoom('Archive', invite: [me]);
    final encryptedRoom = await friend.createRoom('Vault', invite: [me]);
    await friend.enableEncryption(encryptedRoom);
    await me.join(plainRoom);
    await me.join(encryptedRoom);

    final directory = await Directory.systemTemp.createTemp('e2e-upload');
    final plainFile = await _largeFile(directory, 'plain.bin', _plainSize);
    final secretFile = await _largeFile(
      directory,
      'secret.bin',
      _encryptedSize,
    );

    final app = await scenario.launchApp(signedInAs: me);

    await app.tap(find.text('Archive'));
    final memoryBefore = ProcessInfo.currentRss;
    await _sendFile(app, plainFile);
    final event = await friend.waitForEvent(
      plainRoom,
      (event) => (event['content'] as Map)['msgtype'] == 'm.file',
    );
    final memoryGrowth = ProcessInfo.maxRss - memoryBefore;
    expect(memoryGrowth, lessThan(_maxMemoryGrowth));

    final content = (event['content'] as Map).cast<String, Object?>();
    expect(content['filename'], 'plain.bin');
    expect((content['info'] as Map)['size'], _plainSize);
    expect(
      sha256.convert(await friend.download(content['url'] as String)),
      await _sha256Of(plainFile),
    );
    await app.waitFor(find.text('plain.bin'));
    await app.shot('sent-in-timeline');

    await app.tap(find.text('Vault'));
    await _sendFile(app, secretFile);
    await friend.waitForEvent(
      encryptedRoom,
      (event) => event['type'] == 'm.room.encrypted',
    );
    final timeline = NativeTimeline(encryptedRoom);
    await timeline.open();
    late ChatMessage sent;
    await app.waitUntil('the sent file to reach the timeline', () {
      final messages = timeline.readMessages() ?? const <ChatMessage>[];
      final matches = messages.where(
        (message) => switch (message.content) {
          FileContent(:final file) =>
            file.name == 'secret.bin' && message.eventId != null,
          _ => false,
        },
      );
      if (matches.isEmpty) {
        return false;
      }
      sent = matches.first;
      return true;
    });
    timeline.dispose();

    final file =
        (jsonDecode((sent.content as FileContent).file.source) as Map)['file']
            as Map;
    final ciphertext = await friend.download(file['url'] as String);
    expect(
      sha256.convert(ciphertext).bytes,
      _unpaddedBase64((file['hashes'] as Map)['sha256'] as String),
    );
    final cipher = CTRStreamCipher(AESEngine())
      ..init(
        false,
        ParametersWithIV(
          KeyParameter(_unpaddedBase64((file['key'] as Map)['k'] as String)),
          _unpaddedBase64(file['iv'] as String),
        ),
      );
    expect(
      sha256.convert(cipher.process(ciphertext)),
      await _sha256Of(secretFile),
    );

    await directory.delete(recursive: true);
  });
}
