import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' show MediaDevice;
import 'package:meteor/services/call/call_media_devices.dart';

// As flutter_webrtc 1.6.3 listed them: macOS 27.2 on a Mac mini without a
// microphone once WebRTC's audio device module started, and Linux with
// PulseAudio, two sinks and a sine source.
const _macDefaultSpeaker = MediaDevice(
  'default',
  'Mac mini扬声器',
  'audiooutput',
  null,
);
const _macSpeaker = MediaDevice(
  'BuiltInSpeakerDevice',
  'Mac mini扬声器',
  'audiooutput',
  null,
);
const _macNoMicrophone = MediaDevice('', '', 'audioinput', null);
const _linuxDefaultSpeaker = MediaDevice(
  'default: Speaker',
  'default: Speaker',
  'audiooutput',
  null,
);
const _linuxSpeaker = MediaDevice('Speaker', 'Speaker', 'audiooutput', null);
const _linuxHeadphones = MediaDevice(
  'Headphones',
  'Headphones',
  'audiooutput',
  null,
);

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

  group('the device menu offers', () {
    test('on macOS each speaker once, after the system\'s', () {
      final options = CallDeviceOptions.of(const [
        _macDefaultSpeaker,
        _macSpeaker,
      ], systemFirst: true);
      expect(options.system, _macDefaultSpeaker);
      expect(options.devices, [_macSpeaker]);
      expect(options.isEmpty, isFalse);
    });

    test('on Linux each sink once, after the system\'s', () {
      final options = CallDeviceOptions.of(const [
        _linuxDefaultSpeaker,
        _linuxSpeaker,
        _linuxHeadphones,
      ], systemFirst: true);
      expect(options.system, _linuxDefaultSpeaker);
      expect(options.devices, [_linuxSpeaker, _linuxHeadphones]);
    });

    test('nothing for the entry macOS lists without any microphone', () {
      final options = CallDeviceOptions.of(const [
        _macNoMicrophone,
      ], systemFirst: true);
      expect(options.system, isNull);
      expect(options.devices, isEmpty);
      expect(options.isEmpty, isTrue);
    });

    test('the system\'s alone before WebRTC lists the devices it has', () {
      final options = CallDeviceOptions.of(const [
        _macDefaultSpeaker,
      ], systemFirst: true);
      expect(options.system, _macDefaultSpeaker);
      expect(options.devices, isEmpty);
      expect(options.isEmpty, isFalse);
    });

    test('where the system\'s is not listed, every device, once', () {
      const speakers = MediaDevice('{0.0.0}', 'Speakers', 'audiooutput', null);
      const line = MediaDevice('{0.0.1}', 'Line out', 'audiooutput', null);
      final options = CallDeviceOptions.of(const [
        speakers,
        line,
        speakers,
        MediaDevice('', '', 'audiooutput', null),
      ], systemFirst: false);
      expect(options.system, isNull);
      expect(options.devices, [speakers, line]);
      expect(CallDeviceOptions.of(const [], systemFirst: true).isEmpty, isTrue);
      expect(
        CallDeviceOptions.of(const [], systemFirst: false).isEmpty,
        isTrue,
      );
    });
  });
}
