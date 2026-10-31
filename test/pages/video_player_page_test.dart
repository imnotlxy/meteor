import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/playback_problem.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _video = PlayableVideo(
  roomId: '!room:localhost',
  source: 'mxc://localhost/clip',
  fileName: 'clip.webm',
  mimeType: 'video/webm',
  size: 4096,
  aspectRatio: 16 / 9,
);

/// Opens every file as a 4 second 320×180 video, unless it is [unplayable].
class _FakeVideoPlatform extends VideoPlayerPlatform {
  final unplayable = <String>{};
  final disposed = <int>[];
  final _events = <int, StreamController<VideoEvent>>{};
  var _nextId = 0;

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    if (unplayable.contains(Uri.parse(options.dataSource.uri!).path)) {
      throw PlatformException(code: 'missing_plugins');
    }
    final id = _nextId++;
    final events = StreamController<VideoEvent>();
    _events[id] = events;
    events.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(seconds: 4),
        size: const Size(320, 180),
      ),
    );
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _events[playerId]!.stream;

  /// Fails a player that is already playing, as at a stream it cannot
  /// decode.
  void failMidway(int playerId) => _events[playerId]!.addError(
    PlatformException(code: 'missing_plugins', message: 'no decoder'),
  );

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();

  @override
  Future<void> dispose(int playerId) async {
    disposed.add(playerId);
    await _events.remove(playerId)?.close();
  }
}

class _SilentNative extends MeteorNative {
  _SilentNative() : super.forTesting();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async =>
      const NativeCommandResult(ok: true, error: null, json: null, bytes: null);
}

Widget _app(Widget child) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: appLocalizationsDelegates,
  supportedLocales: appSupportedLocales,
  home: child,
);

void main() {
  late _FakeVideoPlatform platform;

  /// How many players were disposed when each lease was released.
  late List<int> releasedAfterDisposing;

  MediaFileLease lease(String path) => MediaFileLease(
    path,
    () => releasedAfterDisposing.add(platform.disposed.length),
  );

  setUp(() {
    platform = _FakeVideoPlatform();
    releasedAfterDisposing = [];
    VideoPlayerPlatform.instance = platform;
    MeteorNative.instanceForTesting = _SilentNative();
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  VideoPlayerPage page({
    required Future<MediaFileLease> Function(PlayableVideo) loadFile,
    PlaybackProblemResolver? resolveProblem,
  }) => VideoPlayerPage(
    video: _video,
    loadFile: loadFile,
    createController: (path) => VideoPlayerController.file(File(path)),
    resolveProblem: resolveProblem ?? (_) => const MediaNotPlayable(),
  );

  testWidgets('a playable video plays and is released when the page closes', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(page(loadFile: (_) async => lease('/cache/clip.webm'))),
    );
    await tester.pumpAndSettle();

    expect(find.byTooltip('Pause'), findsOneWidget);
    expect(find.text('0:04'), findsOneWidget);
    expect(find.byTooltip('Download clip.webm'), findsOneWidget);

    expect(releasedAfterDisposing, isEmpty, reason: 'the player has the file');

    await tester.pumpWidget(_app(const SizedBox()));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    expect(platform.disposed, [0]);
    expect(releasedAfterDisposing, [
      1,
    ], reason: 'the cache may evict the file once the player let it go');
  });

  testWidgets('a video without its decoder names it, says how to install it '
      'and offers the download', (tester) async {
    platform.unplayable.add('/cache/clip.webm');
    await tester.pumpWidget(
      _app(
        page(
          loadFile: (_) async => lease('/cache/clip.webm'),
          resolveProblem: (_) => const MissingCodecs(['VP8 decoder']),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('This cannot be played here'), findsNothing);
    expect(find.textContaining('VP8 decoder'), findsOneWidget);
    expect(find.textContaining('gst-libav'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Download'), findsOneWidget);
    expect(find.byTooltip('Download clip.webm'), findsOneWidget);
    expect(find.byTooltip('Pause'), findsNothing);
  });

  testWidgets('a file that cannot be played at all still offers the '
      'download', (tester) async {
    platform.unplayable.add('/cache/clip.webm');
    await tester.pumpWidget(
      _app(page(loadFile: (_) async => lease('/cache/clip.webm'))),
    );
    await tester.pumpAndSettle();

    expect(find.text('This cannot be played here'), findsOneWidget);
    expect(find.textContaining('gst-libav'), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Download'), findsOneWidget);
  });

  testWidgets('a failed fetch can be retried', (tester) async {
    var attempts = 0;
    await tester.pumpWidget(
      _app(
        page(
          loadFile: (_) async {
            attempts++;
            if (attempts == 1) {
              throw const HubException('network');
            }
            return lease('/cache/clip.webm');
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(attempts, 2);
    expect(find.byTooltip('Pause'), findsOneWidget);
  });

  testWidgets('a video that fails while playing explains why and is '
      'released', (tester) async {
    await tester.pumpWidget(
      _app(
        page(
          loadFile: (_) async => lease('/cache/clip.webm'),
          resolveProblem: (_) => const MissingCodecs(['H.264 decoder']),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byTooltip('Pause'), findsOneWidget);

    platform.failMidway(0);
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));

    expect(find.byTooltip('Pause'), findsNothing);
    expect(find.textContaining('H.264 decoder'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Download'), findsOneWidget);
    expect(platform.disposed, [0]);
    expect(releasedAfterDisposing, [1]);

    await tester.pumpWidget(_app(const SizedBox()));
    expect(releasedAfterDisposing, [1], reason: 'released once');
  });

  testWidgets('a video too large for the media cache offers the download '
      'instead of a retry', (tester) async {
    await tester.pumpWidget(
      _app(
        page(
          loadFile: (_) async => throw const HubException(
            'too large',
            code: HubErrorCode.tooLarge,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Too large to play here'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Download'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
  });
}
