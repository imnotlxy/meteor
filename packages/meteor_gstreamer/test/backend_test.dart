import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:meteor_gstreamer/meteor_gstreamer.dart';
import 'package:meteor_gstreamer/src/backend.dart';
import 'package:meteor_gstreamer/src/just_audio.dart';
import 'package:meteor_gstreamer/src/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'fake_rust.dart';

void main() {
  test('registering opens the backend, so a hot restart cleans up at once', () {
    expect(GstBackend.opened, isNull);

    MeteorGstreamer.registerWith();

    expect(GstBackend.opened, isNotNull);
  });

  group('registering', () {
    late JustAudioPlatform audioBefore;

    setUp(() => audioBefore = JustAudioPlatform.instance);
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      JustAudioPlatform.instance = audioBefore;
    });

    test('plays video and audio on Linux', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;

      MeteorGstreamer.registerWith();

      expect(VideoPlayerPlatform.instance, isA<GstVideoPlayer>());
      expect(JustAudioPlatform.instance, isA<GstJustAudio>());
    });

    test('plays only video on Windows, which has an audio player', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;

      MeteorGstreamer.registerWith();

      expect(VideoPlayerPlatform.instance, isA<GstVideoPlayer>());
      expect(JustAudioPlatform.instance, same(audioBefore));
    });
  });

  group('players', () {
    late FakeRust rust;

    setUp(() => rust = FakeRust());
    tearDown(() => rust.close());

    test('no longer listening to a player stops it in Rust', () async {
      final player = rust.backend.open('file:///clip.mp4', video: true)!;
      final subscription = rust.backend.events(player.id).listen((_) {});

      await subscription.cancel();

      expect(rust.disposed, [player.id]);
      expect(rust.backend.trackedPlayerCount, 0);
      rust.backend.dispose(player.id);
      expect(rust.disposed, [player.id], reason: 'disposed only once');
    });

    test('a failure is kept until its player is disposed', () async {
      const uri = 'file:///broken.ogg';
      final player = rust.backend.open(uri, video: false)!;
      final events = rust.backend.events(player.id).toList();
      rust.fail();
      await pumpEventQueue();

      expect(rust.backend.failureFor(uri), isA<GstUnsupportedFile>());

      rust.backend.dispose(player.id);
      await events;
      expect(rust.backend.failureFor(uri), isNull);
      expect(rust.backend.trackedPlayerCount, 0);
    });
  });
}
