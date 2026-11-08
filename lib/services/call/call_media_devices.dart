// The capture and playback devices calls can use, as WebRTC sees them.
import 'dart:async';
import 'dart:io';

import 'package:livekit_client/livekit_client.dart';

/// Lists devices and tells when they change. WebRTC's own enumeration, so
/// only to be used under a CallMediaLease.
abstract interface class CallDeviceCatalog {
  Future<List<MediaDevice>> list();

  /// Each time a device comes or goes, as the platform tells WebRTC: no
  /// polling. Linux's WebRTC only tells of audio devices.
  Stream<void> get changes;
}

class WebRtcDeviceCatalog implements CallDeviceCatalog {
  const WebRtcDeviceCatalog();

  @override
  Future<List<MediaDevice>> list() => Hardware.instance.enumerateDevices();

  @override
  Stream<void> get changes => Hardware.instance.onDeviceChange.stream;
}

/// Which kinds of device the platform lets a call choose; the others follow
/// the system.
class CallDeviceChoice {
  final bool audioInput;
  final bool audioOutput;

  const CallDeviceChoice({required this.audioInput, required this.audioOutput});

  /// livekit_client picks microphones on desktops only, and outputs
  /// everywhere but on iOS, where the system routes audio.
  static CallDeviceChoice get platform => CallDeviceChoice(
    audioInput: Platform.isLinux || Platform.isMacOS || Platform.isWindows,
    audioOutput: !Platform.isIOS,
  );
}

enum CallDeviceKind {
  audioInput('audioinput'),
  videoInput('videoinput'),
  audioOutput('audiooutput');

  const CallDeviceKind(this.wire);

  /// The kind as WebRTC names it.
  final String wire;

  static CallDeviceKind? of(MediaDevice device) {
    for (final kind in values) {
      if (kind.wire == device.kind) return kind;
    }
    return null;
  }
}
