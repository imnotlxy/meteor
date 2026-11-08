import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/call_media_engine.dart';
import 'package:meteor/services/call/call_media_guard_record.dart';
import 'package:meteor/services/call/network_manager_connectivity.dart';
import 'package:meteor/services/call/pulse_audio_probe.dart';

class _FakeRecord implements CallMediaGuardRecord {
  String? id;

  @override
  String? swap(String? id) {
    final previous = this.id;
    this.id = id;
    return previous;
  }
}

class _FakeWebRtc implements AudioDeviceGuards {
  PulseAudioProblem? problem;
  int probes = 0;
  final held = <String>{};
  final closed = <String>[];
  int _made = 0;
  final record = _FakeRecord();

  CallMediaEngine engine({bool needsPulseAudio = true}) => CallMediaEngine(
    needsPulseAudio: needsPulseAudio,
    probePulseAudio: () async {
      probes++;
      return problem;
    },
    guards: this,
    record: record,
  );

  int get opened => _made;

  @override
  Future<String> open() async {
    final id = 'guard${++_made}';
    held.add(id);
    return id;
  }

  @override
  Future<void> close(String id) async {
    held.remove(id);
    closed.add(id);
  }
}

void main() {
  test("a lease puts connectivity_plus's NetworkManager behind a check that it is there", () async {
    final original = ConnectivityPlatform.instance;
    addTearDown(() => ConnectivityPlatform.instance = original);
    ConnectivityPlatform.instance = ConnectivityPlusLinuxPlugin();

    final lease = await _FakeWebRtc().engine().acquire();
    addTearDown(lease.release);

    expect(
      ConnectivityPlatform.instance,
      isA<NetworkManagerTolerantConnectivity>(),
    );
  });

  test(
    'without a sound server no lease is given and WebRTC stays untouched',
    () async {
      final webrtc = _FakeWebRtc()..problem = PulseAudioProblem.noServer;
      final engine = webrtc.engine();

      await expectLater(
        engine.acquire(),
        throwsA(
          isA<CallMediaUnavailable>().having(
            (e) => e.problem,
            'problem',
            CallMediaProblem.noAudioService,
          ),
        ),
      );
      expect(webrtc.opened, 0);
      expect(webrtc.record.id, isNull);
    },
  );

  test(
    'the device opens after a successful probe and closes with the last lease',
    () async {
      final webrtc = _FakeWebRtc();
      final engine = webrtc.engine();

      final first = await engine.acquire();
      final second = await engine.acquire();
      expect((webrtc.probes, webrtc.opened), (1, 1));
      expect(webrtc.record.id, 'guard1');

      await first.release();
      await first.release();
      expect(webrtc.closed, isEmpty);
      await second.release();
      expect(webrtc.closed, ['guard1']);
      expect(webrtc.held, isEmpty);
      expect(webrtc.record.id, isNull);
    },
  );

  test('every call that opens the device again probes again', () async {
    final webrtc = _FakeWebRtc();
    final engine = webrtc.engine();

    await (await engine.acquire()).release();
    webrtc.problem = PulseAudioProblem.noServer;
    await expectLater(engine.acquire(), throwsA(isA<CallMediaUnavailable>()));

    webrtc.problem = null;
    await engine.acquire();
    expect((webrtc.probes, webrtc.opened), (3, 2));
  });

  test('platforms without PulseAudio do not probe', () async {
    final webrtc = _FakeWebRtc()..problem = PulseAudioProblem.noLibrary;
    final engine = webrtc.engine(needsPulseAudio: false);

    await engine.acquire();
    expect((webrtc.probes, webrtc.opened), (0, 1));
  });

  test('leases taken at once open the device once', () async {
    final webrtc = _FakeWebRtc();
    final engine = webrtc.engine();

    await Future.wait([engine.acquire(), engine.acquire(), engine.acquire()]);
    expect((webrtc.probes, webrtc.opened), (1, 1));
  });

  test(
    'the engine after a hot restart closes the guard its predecessor held',
    () async {
      final webrtc = _FakeWebRtc();
      await webrtc.engine().acquire();

      final restarted = webrtc.engine();
      final lease = await restarted.acquire();
      expect(webrtc.closed, ['guard1']);
      expect(webrtc.held, {'guard2'});

      await lease.release();
      expect(webrtc.held, isEmpty);
      expect(webrtc.record.id, isNull);
    },
  );

  test(
    'a predecessor\'s guard goes even when the sound server is gone',
    () async {
      final webrtc = _FakeWebRtc();
      await webrtc.engine().acquire();

      webrtc.problem = PulseAudioProblem.noServer;
      await expectLater(
        webrtc.engine().acquire(),
        throwsA(isA<CallMediaUnavailable>()),
      );
      expect(webrtc.held, isEmpty);
    },
  );
}
