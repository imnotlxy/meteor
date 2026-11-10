import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/call_media_devices.dart';

void main() {
  test('tells of a change from any source', () async {
    final audio = StreamController<void>.broadcast();
    final cameras = StreamController<void>.broadcast();
    var changes = 0;
    final listening = mergeDeviceChanges([audio.stream, cameras.stream])
        .listen((_) => changes++);

    cameras.add(null);
    await pumpEventQueue();
    expect(changes, 1);
    audio.add(null);
    await pumpEventQueue();
    expect(changes, 2);
    await listening.cancel();
  });

  test('listens to the sources only while it is listened to', () async {
    final cameras = StreamController<void>.broadcast();
    final merged = mergeDeviceChanges([cameras.stream]);
    expect(cameras.hasListener, isFalse);

    final listening = merged.listen((_) {});
    expect(cameras.hasListener, isTrue);
    await listening.cancel();
    expect(cameras.hasListener, isFalse);
  });
}
