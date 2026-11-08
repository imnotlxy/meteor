// The one door to WebRTC: nothing may reach flutter_webrtc or livekit_client
// outside a `CallMediaLease`, because WebRTC opens the audio device whenever
// a peer connection is made while no other one exists, and on Linux it aborts
// the process when that fails (see pulse_audio_probe.dart).
import 'dart:async';
import 'dart:io';

import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;

import 'call_media_guard_record.dart';
import 'network_manager_connectivity.dart';
import 'pulse_audio_probe.dart';

/// Why call media cannot start on this machine.
enum CallMediaProblem {
  /// Linux without a reachable PulseAudio or PipeWire-Pulse server, or
  /// without libpulse itself.
  noAudioService,
}

class CallMediaUnavailable implements Exception {
  const CallMediaUnavailable(this.problem);

  final CallMediaProblem problem;

  @override
  String toString() => 'CallMediaUnavailable(${problem.name})';
}

/// Keeps WebRTC's audio device open from before a call connects until it has
/// ended. Released once the call's peer connections are closed.
abstract interface class CallMediaLease {
  Future<void> release();
}

/// Opens and closes the idle peer connections that keep WebRTC's audio
/// device open, each named by its id in the WebRTC plugin.
abstract interface class AudioDeviceGuards {
  Future<String> open();

  /// Closes the guard [id] and lets go of everything the plugin keeps for it.
  Future<void> close(String id);
}

/// Hands out [CallMediaLease]s, checking before the audio device opens that
/// opening it cannot take the process down.
///
/// WebRTC opens the device with the first peer connection there is and closes
/// it with the last one. While a lease is held, one extra idle connection, the
/// guard, keeps it open: so the device opens right after the check, not
/// whenever the call gets around to connecting, and a call that loses its
/// audio service and then reconnects its peer connections cannot make it open
/// again.
///
/// The check cannot cover the moment between itself and WebRTC opening the
/// device: a sound server that goes away right then still aborts the process,
/// and nothing short of another WebRTC build can turn that abort into an
/// error.
///
/// The guard outlives a hot restart, as the plugin does, so its id is kept in
/// a [CallMediaGuardRecord] the next engine closes it by.
class CallMediaEngine {
  CallMediaEngine({
    Future<PulseAudioProblem?> Function()? probePulseAudio,
    AudioDeviceGuards? guards,
    CallMediaGuardRecord? record,
    bool? needsPulseAudio,
  }) : _probePulseAudio = probePulseAudio ?? _defaultProbe,
       _guards = guards ?? const _WebRtcGuards(),
       _record = record ?? CallMediaGuardRecord.process,
       _needsPulseAudio = needsPulseAudio ?? Platform.isLinux;

  static Future<PulseAudioProblem?> _defaultProbe() => probePulseAudio();

  /// The engine of the app.
  static final instance = CallMediaEngine();

  final Future<PulseAudioProblem?> Function() _probePulseAudio;
  final AudioDeviceGuards _guards;
  final CallMediaGuardRecord _record;
  final bool _needsPulseAudio;

  Future<void> _queue = Future.value();
  int _leases = 0;
  String? _guard;

  /// A lease for one call, or [CallMediaUnavailable].
  Future<CallMediaLease> acquire() => _serialized(() async {
    // livekit_client is only reached under a lease, so its network check is
    // made safe here, before any call connects.
    NetworkManagerTolerantConnectivity.install();
    if (_leases == 0) {
      final leftOver = _record.swap(null);
      if (leftOver != null) await _guards.close(leftOver);
      if (_needsPulseAudio && await _probePulseAudio() != null) {
        throw const CallMediaUnavailable(CallMediaProblem.noAudioService);
      }
      final guard = await _guards.open();
      _record.swap(guard);
      _guard = guard;
    }
    _leases++;
    return _Lease(this);
  });

  Future<void> _release() => _serialized(() async {
    _leases--;
    if (_leases > 0) return;
    final guard = _guard;
    _guard = null;
    _record.swap(null);
    if (guard != null) await _guards.close(guard);
  });

  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }
}

/// Guards made through the plugin's channel directly rather than as
/// `RTCPeerConnection`s, which would subscribe to events nobody reads here.
class _WebRtcGuards implements AudioDeviceGuards {
  const _WebRtcGuards();

  @override
  Future<String> open() async {
    final response =
        await webrtc.WebRTC.invokeMethod<Map<Object?, Object?>, void>(
          'createPeerConnection',
          <String, Object?>{
            'configuration': <String, Object?>{},
            'constraints': <String, Object?>{
              'mandatory': <String, Object?>{},
              'optional': <Object?>[],
            },
          },
        );
    return response!['peerConnectionId']! as String;
  }

  /// Dispose drops the plugin's observer and event channel; close then drops
  /// the connection itself, which the desktop plugins keep until then.
  @override
  Future<void> close(String id) async {
    final args = <String, Object?>{'peerConnectionId': id};
    try {
      await webrtc.WebRTC.invokeMethod<void, void>(
        'peerConnectionDispose',
        args,
      );
    } finally {
      await webrtc.WebRTC.invokeMethod<void, void>('peerConnectionClose', args);
    }
  }
}

class _Lease implements CallMediaLease {
  _Lease(this._engine);

  final CallMediaEngine _engine;
  bool _released = false;

  @override
  Future<void> release() async {
    if (_released) return;
    _released = true;
    await _engine._release();
  }
}
