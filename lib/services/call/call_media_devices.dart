// The capture and playback devices calls can use, as WebRTC sees them.
import 'dart:async';
import 'dart:io';

import 'package:livekit_client/livekit_client.dart';

import 'camera_portal.dart';

/// Lists devices and tells when they change. WebRTC's own enumeration, so
/// only to be used under a CallMediaLease.
abstract interface class CallDeviceCatalog {
  Future<List<MediaDevice>> list();

  /// Each time a device comes or goes, as the platform tells: no polling.
  Stream<void> get changes;
}

class WebRtcDeviceCatalog implements CallDeviceCatalog {
  const WebRtcDeviceCatalog({this.cameraPortal});

  /// Tells of the cameras of a Flatpak sandbox. Linux's WebRTC only tells
  /// of audio devices, and outside a sandbox nothing tells of cameras.
  final CameraPortal? cameraPortal;

  @override
  Future<List<MediaDevice>> list() => Hardware.instance.enumerateDevices();

  @override
  Stream<void> get changes => mergeDeviceChanges([
    Hardware.instance.onDeviceChange.stream,
    ?cameraPortal?.changes,
  ]);
}

/// One stream of the changes that any of [sources] tells of, which listens
/// to them for as long as it is listened to.
Stream<void> mergeDeviceChanges(List<Stream<void>> sources) {
  final listening = <StreamSubscription<void>>[];
  late final StreamController<void> merged;
  merged = StreamController<void>(
    onListen: () {
      for (final source in sources) {
        listening.add(source.listen((_) => merged.add(null)));
      }
    },
    onCancel: () async {
      await [for (final each in listening) each.cancel()].wait;
      listening.clear();
    },
  );
  return merged.stream;
}

/// Which kinds of device the platform lets a call choose; the others follow
/// the system.
class CallDeviceChoice {
  final bool audioInput;
  final bool audioOutput;

  /// The first microphone and the first output listed are the system's,
  /// which is what a call uses for a kind nobody chose a device of. Where
  /// they are not, nothing tells which of the listed ones the system uses.
  final bool systemAudioFirst;

  const CallDeviceChoice({
    required this.audioInput,
    required this.audioOutput,
    this.systemAudioFirst = false,
  });

  /// livekit_client picks microphones on desktops only, and outputs
  /// everywhere but on iOS, where the system routes audio. WebRTC lists
  /// the system's device first, as "default", on Linux and macOS only.
  static CallDeviceChoice get platform => CallDeviceChoice(
    audioInput: Platform.isLinux || Platform.isMacOS || Platform.isWindows,
    audioOutput: !Platform.isIOS,
    systemAudioFirst: Platform.isLinux || Platform.isMacOS,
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
