import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCRtpTransceiver;
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/call_media_room.dart';
import 'package:livekit_client/livekit_client.dart' show LocalVideoTrack;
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

  group('a shared track taken out of the call', () {
    late List<String> calls;

    setUp(() {
      calls = [];
      const webrtc = MethodChannel('FlutterWebRTC.Method');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(webrtc, (call) async {
        calls.add(call.method);
        if (call.method != 'getDisplayMedia') return null;
        return {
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
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(webrtc, null));
    });

    Future<(LocalVideoTrack, _Transceiver)> sentTrack() async {
      final track = await LocalVideoTrack.createScreenShareTrack();
      final transceiver = _Transceiver(calls);
      track.transceiver = transceiver;
      calls.clear();
      return (track, transceiver);
    }

    test(
      'stops the transceiver it was sent on once the track is stopped',
      () async {
        final (track, transceiver) = await sentTrack();

        await unpublishSharedTrack(
          track,
          participant: null,
          callClosed: () => false,
        );

        expect(transceiver.stops, 1);
        expect(calls.last, 'transceiverStop');
        expect(calls.sublist(0, calls.length - 1), contains('trackDispose'));
      },
    );

    test('leaves the transceiver to a call that closed', () async {
      final (track, transceiver) = await sentTrack();

      await unpublishSharedTrack(
        track,
        participant: null,
        callClosed: () => true,
      );

      expect(transceiver.stops, 0);
      expect(calls, contains('trackDispose'));
    });

    test(
      'is done when the peer connection took the transceiver along',
      () async {
        final (track, transceiver) = await sentTrack();
        transceiver.failure = PlatformException(code: 'rtpTransceiverStop');

        await unpublishSharedTrack(
          track,
          participant: null,
          callClosed: () => false,
        );

        expect(transceiver.stops, 1);
      },
    );
  });
}

class _Transceiver implements RTCRtpTransceiver {
  _Transceiver(this.calls);

  final List<String> calls;
  int stops = 0;
  PlatformException? failure;

  @override
  Future<void> stop() async {
    stops++;
    calls.add('transceiverStop');
    if (failure case final failure?) throw failure;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
