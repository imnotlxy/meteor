import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/call_media_room.dart';
import 'package:meteor/services/call/livekit_call_media_room.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a screen captured only after the room is gone is released, and '
      'nothing is told of it', () async {
    final asked = Completer<void>();
    final captured = Completer<Object?>();
    final calls = <String>[];
    const webrtc = MethodChannel('FlutterWebRTC.Method');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(webrtc, (call) {
      calls.add(call.method);
      if (call.method != 'getDisplayMedia') return null;
      asked.complete();
      return captured.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(webrtc, null));

    final room = await createLiveKitCallMediaRoom(
      encrypted: false,
      devices: const [],
    );
    // livekit_client waits for a room that never connected to disconnect,
    // which a room whose connecting failed is spared.
    await expectLater(
      room.connect('ws://127.0.0.1:1', 'token'),
      throwsA(isA<CallSfuException>()),
    );
    final events = <CallMediaRoomEvent>[];
    room.events.listen(events.add);
    final sharing = room.setScreenShareEnabled(true, source: 'screen-1');
    await asked.future;

    await room.dispose();
    calls.clear();
    captured.complete({
      'streamId': 'stream',
      'audioTracks': <Object?>[],
      'videoTracks': [
        {
          'id': 'screen',
          'label': 'screen',
          'kind': 'video',
          'enabled': true,
          'settings': <Object?, Object?>{},
        },
      ],
    });

    await sharing;
    expect(calls, contains('trackDispose'));
    expect(events, isEmpty);
  });
}
