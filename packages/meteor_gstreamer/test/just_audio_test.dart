import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:meteor_gstreamer/src/just_audio.dart';

import 'fake_rust.dart';

LoadRequest _load() => LoadRequest(
  audioSourceMessage: ProgressiveAudioSourceMessage(
    id: 'voice',
    uri: 'file:///cache/voice.ogg',
  ),
);

void main() {
  late FakeRust rust;
  late GstAudioPlayer player;

  setUp(() {
    rust = FakeRust();
    player = GstAudioPlayer('voice', rust.backend);
  });

  tearDown(() async {
    await player.dispose(DisposeRequest());
    rust.close();
  });

  test('a speed chosen before loading reaches the player', () async {
    await player.setSpeed(SetSpeedRequest(speed: 1.5));
    expect(rust.rates, isEmpty);

    final loading = player.load(_load());
    expect(rust.rates, [1.5]);
    rust.initialize();
    await loading;
  });

  test('a seek on a file that failed to load returns right away', () async {
    final loading = player.load(_load());
    rust.fail();
    await expectLater(loading, throwsA(isA<PlatformException>()));

    expect(
      await isDone(player.seek(SeekRequest(position: Duration.zero))),
      isTrue,
    );
    expect(rust.seeks, isEmpty, reason: 'a failed player is stopped');
  });

  test('a seek ends when the player confirms it or fails', () async {
    final loading = player.load(_load());
    rust.initialize();
    await loading;

    final confirmed = player.seek(SeekRequest(position: Duration.zero));
    expect(await isDone(confirmed), isFalse);
    rust.post({'type': 'seekDone', 'positionMs': 0});
    expect(await isDone(confirmed), isTrue);

    final overtaken = player.seek(
      SeekRequest(position: const Duration(seconds: 1)),
    );
    final latest = player.seek(
      SeekRequest(position: const Duration(seconds: 2)),
    );
    rust.post({'type': 'seekDone', 'positionMs': 2000});
    expect(await isDone(overtaken), isTrue);
    expect(await isDone(latest), isTrue);

    final failing = player.seek(SeekRequest(position: Duration.zero));
    rust.fail();
    expect(await isDone(failing), isTrue);
  });

  test('a seek ends when the player is released', () async {
    final loading = player.load(_load());
    rust.initialize();
    await loading;

    final released = player.seek(SeekRequest(position: Duration.zero));
    await player.dispose(DisposeRequest());
    expect(await isDone(released), isTrue);
  });

  test('volume and speed changes after disposal are ignored', () async {
    final loading = player.load(_load());
    rust.initialize();
    await loading;
    await player.dispose(DisposeRequest());

    await player.setVolume(SetVolumeRequest(volume: 0.5));
    await player.setSpeed(SetSpeedRequest(speed: 2));
    expect(rust.rates, isEmpty);
  });
}
