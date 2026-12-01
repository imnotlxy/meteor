import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_looping_video.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import '../support/app_harness.dart';

PlayableVideo _video(String name) => PlayableVideo(
  roomId: '!room:localhost',
  source: 'mxc://localhost/$name',
  fileName: '$name.mp4',
  size: 4096,
);

/// Opens every file as a 2 second 320×180 clip and records what each player
/// was told. While [createGate] or [disposeGate] is set, creating or
/// disposing a player waits for it.
class _FakeVideoPlatform extends VideoPlayerPlatform {
  Completer<void>? createGate;
  Completer<void>? disposeGate;
  final created = <int>[];
  final disposed = <int>[];
  final volumes = <int, double>{};
  final looping = <int, bool>{};
  final playing = <int>{};
  final _events = <int, StreamController<VideoEvent>>{};
  var _nextId = 0;

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final gate = createGate;
    if (gate != null) {
      await gate.future;
    }
    final id = _nextId++;
    created.add(id);
    final events = StreamController<VideoEvent>();
    _events[id] = events;
    events.add(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(seconds: 2),
        size: const Size(320, 180),
      ),
    );
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _events[playerId]!.stream;

  @override
  Future<void> setLooping(int playerId, bool looping) async =>
      this.looping[playerId] = looping;

  @override
  Future<void> play(int playerId) async => playing.add(playerId);

  @override
  Future<void> pause(int playerId) async => playing.remove(playerId);

  @override
  Future<void> setVolume(int playerId, double volume) async =>
      volumes[playerId] = volume;

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox(key: Key('video-texture'));

  @override
  Future<void> dispose(int playerId) async {
    final gate = disposeGate;
    if (gate != null) {
      await gate.future;
    }
    disposed.add(playerId);
    playing.remove(playerId);
    await _events.remove(playerId)?.close();
  }
}

void main() {
  group('InlineVideoSlots', () {
    test('grants freed slots in the order they were asked for', () {
      final slots = InlineVideoSlots(capacity: 1);
      final granted = <String>[];
      InlineVideoSlot? held;
      slots.request((slot) {
        granted.add('a');
        held = slot;
      });
      slots.request((slot) {
        granted.add('b');
        held = slot;
      });
      final cancelled = slots.request((_) => granted.add('c'));
      slots.request((slot) {
        granted.add('d');
        held = slot;
      });
      cancelled.cancel();

      expect(granted, ['a']);
      held!.release();
      expect(granted, ['a', 'b']);
      final second = held!;
      second.release();
      second.release();
      expect(granted, ['a', 'b', 'd']);
      expect(slots.heldCountForTesting, 1);
      expect(slots.waitingCountForTesting, 0);
    });
  });

  late _FakeVideoPlatform platform;
  late List<String> loaded;
  late List<String> released;

  setUp(() {
    platform = _FakeVideoPlatform();
    final platformVideo = VideoPlayerPlatform.instance;
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = platformVideo);
    loaded = [];
    released = [];
  });

  Future<MediaFileLease> loadFile(PlayableVideo video) async {
    loaded.add(video.source);
    return MediaFileLease(
      '/cache/${video.fileName}',
      () => released.add(video.source),
    );
  }

  Widget inline(
    PlayableVideo video, {
    required bool plays,
    InlineVideoSlots? slots,
    VideoFileLoader? load,
  }) => SizedBox(
    width: 160,
    height: 90,
    child: InlineLoopingVideo(
      video: video,
      plays: plays,
      still: const ColoredBox(color: Color(0xFF000000), key: Key('still')),
      loadFile: load ?? loadFile,
      createController: (path) => VideoPlayerController.file(File(path)),
      slots: slots ?? InlineVideoSlots(capacity: 3),
    ),
  );

  Widget app(Widget child) => testApp(home: Scaffold(body: child));

  testWidgets('a hidden clip loads nothing', (tester) async {
    await tester.pumpWidget(app(inline(_video('a'), plays: false)));
    await tester.pumpAndSettle();

    expect(loaded, isEmpty);
    expect(platform.created, isEmpty);
    expect(find.byKey(const Key('still')), findsOneWidget);
  });

  testWidgets('a shown clip loops muted, and is released once hidden', (
    tester,
  ) async {
    await tester.pumpWidget(app(inline(_video('a'), plays: true)));
    await tester.pumpAndSettle();

    expect(loaded, ['mxc://localhost/a']);
    final player = platform.created.single;
    expect(platform.volumes[player], 0);
    expect(platform.looping[player], isTrue);
    expect(platform.playing, contains(player));
    expect(find.byKey(const Key('video-texture')), findsOneWidget);

    await tester.pumpWidget(app(inline(_video('a'), plays: false)));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));

    expect(platform.disposed, [player]);
    expect(released, ['mxc://localhost/a']);
    expect(find.byKey(const Key('video-texture')), findsNothing);
    expect(find.byKey(const Key('still')), findsOneWidget);
  });

  testWidgets('clips beyond the player limit wait for a free one', (
    tester,
  ) async {
    final slots = InlineVideoSlots(capacity: 1);
    Widget both({required bool firstPlays}) => app(
      Column(
        children: [
          inline(_video('a'), plays: firstPlays, slots: slots),
          inline(_video('b'), plays: true, slots: slots),
        ],
      ),
    );

    await tester.pumpWidget(both(firstPlays: true));
    await tester.pumpAndSettle();
    expect(loaded, ['mxc://localhost/a']);
    expect(slots.heldCountForTesting, 1);

    await tester.pumpWidget(both(firstPlays: false));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(loaded, ['mxc://localhost/a', 'mxc://localhost/b']);
    expect(platform.disposed, [0]);
    expect(platform.playing, {1});
    expect(slots.heldCountForTesting, 1);
  });

  testWidgets('a clip that fails to load keeps its still and frees its slot', (
    tester,
  ) async {
    final slots = InlineVideoSlots(capacity: 1);
    var attempts = 0;
    Future<MediaFileLease> failing(PlayableVideo video) async {
      attempts++;
      throw const HubException('gone', code: HubErrorCode.notFound);
    }

    await tester.pumpWidget(
      app(inline(_video('a'), plays: true, slots: slots, load: failing)),
    );
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      app(inline(_video('a'), plays: true, slots: slots, load: failing)),
    );
    await tester.pumpAndSettle();

    expect(attempts, 1);
    expect(slots.heldCountForTesting, 0);
    expect(find.byKey(const Key('still')), findsOneWidget);
  });

  testWidgets('a stopped clip holds its slot until its player is disposed', (
    tester,
  ) async {
    final slots = InlineVideoSlots(capacity: 1);
    Widget both({required bool firstPlays}) => app(
      Column(
        children: [
          inline(_video('a'), plays: firstPlays, slots: slots),
          inline(_video('b'), plays: !firstPlays, slots: slots),
        ],
      ),
    );

    await tester.pumpWidget(both(firstPlays: true));
    await tester.pumpAndSettle();
    expect(platform.playing, {0});

    final disposeGate = platform.disposeGate = Completer<void>();
    await tester.pumpWidget(both(firstPlays: false));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(loaded, ['mxc://localhost/a']);
    expect(slots.heldCountForTesting, 1);
    expect(slots.waitingCountForTesting, 1);

    disposeGate.complete();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(platform.disposed, [0]);
    expect(loaded, ['mxc://localhost/a', 'mxc://localhost/b']);
    expect(platform.playing, {1});
  });

  testWidgets('a player still being created counts against the limit', (
    tester,
  ) async {
    final slots = InlineVideoSlots(capacity: 1);
    Widget both({required bool firstPlays}) => app(
      Column(
        children: [
          inline(_video('a'), plays: firstPlays, slots: slots),
          inline(_video('b'), plays: !firstPlays, slots: slots),
        ],
      ),
    );

    final createGate = platform.createGate = Completer<void>();
    await tester.pumpWidget(both(firstPlays: true));
    await tester.pumpAndSettle();
    expect(loaded, ['mxc://localhost/a']);
    expect(platform.created, isEmpty);

    await tester.pumpWidget(both(firstPlays: false));
    await tester.pumpAndSettle();
    expect(loaded, ['mxc://localhost/a']);
    expect(slots.heldCountForTesting, 1);

    platform.createGate = null;
    createGate.complete();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(platform.disposed, [0]);
    expect(released, ['mxc://localhost/a']);
    expect(loaded, ['mxc://localhost/a', 'mxc://localhost/b']);
    expect(platform.playing, {1});
  });

  testWidgets('a clip hidden while waiting for a slot leaves the line', (
    tester,
  ) async {
    final slots = InlineVideoSlots(capacity: 1);
    Widget both({required bool secondPlays}) => app(
      Column(
        children: [
          inline(_video('a'), plays: true, slots: slots),
          inline(_video('b'), plays: secondPlays, slots: slots),
        ],
      ),
    );

    await tester.pumpWidget(both(secondPlays: true));
    await tester.pumpAndSettle();
    expect(slots.waitingCountForTesting, 1);

    await tester.pumpWidget(both(secondPlays: false));
    await tester.pumpAndSettle();
    expect(slots.waitingCountForTesting, 0);
    expect(loaded, ['mxc://localhost/a']);
  });
}
