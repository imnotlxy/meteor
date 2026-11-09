@TestOn('mac-os || windows')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_files/src/native_clipboard.dart';

// A 1x1 transparent PNG.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
  '60e6kgAAAABJRU5ErkJggg==',
);

/// Prepares a copy for [port] and blocks until the crate posted it, so that
/// it is still queued when this returns; true when the post went through.
bool _prepareAndWaitForThePost(int port) {
  final before = preparedCopyCounts();
  prepareCopyTo(port, _png, original: _png, originalMimeType: 'image/png');
  while (true) {
    final now = preparedCopyCounts();
    if (now.posted > before.posted) return true;
    if (now.unposted > before.unposted) return false;
  }
}

Future<void> _untilNoneHeld() async {
  while (preparedCopyCounts().held > 0) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Nothing here copies, so the real clipboard stays as it was: the prepared
/// copies only go to Dart and are freed by the crate.
void main() {
  test('a copy left on a closed port is freed', () async {
    final port = RawReceivePort((_) => fail('the copy was not to arrive'));
    expect(_prepareAndWaitForThePost(port.sendPort.nativePort), isTrue);
    expect(preparedCopyCounts().held, 1);
    port.close();
    await _untilNoneHeld();
  });

  test('a copy left when its isolate exits is freed', () async {
    final posted = await Isolate.run(
      () => _prepareAndWaitForThePost(RawReceivePort().sendPort.nativePort),
    );
    expect(posted, isTrue);
    await _untilNoneHeld();
  });

  test('a copy that cannot be posted is freed at once', () {
    final port = RawReceivePort()..close();
    expect(_prepareAndWaitForThePost(port.sendPort.nativePort), isFalse);
    expect(preparedCopyCounts().held, 0);
  });

  // Last, since the copy stays held until the list is collected.
  test('a copy arrives as the bytes of its address', () async {
    final port = ReceivePort();
    expect(_prepareAndWaitForThePost(port.sendPort.nativePort), isTrue);
    final prepared = await port.first as List<Object?>;
    expect((prepared.single! as Uint8List).length, 8);
    expect(preparedCopyCounts().held, 1);
  });
}
