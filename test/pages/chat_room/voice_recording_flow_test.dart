import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:record_platform_interface/record_platform_interface.dart';

import '../../support/fake_audio.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!voice:localhost';
const _fixtures = 'test/services/attachments/voice_fixtures';

/// How long a.ogg plays, and b.ogg joined onto it, where the last packet of
/// a.ogg plays to its end. No test takes as long to record either.
const _firstSegmentMillis = 1000;
const _joinedMillis = 1720;

final _micButton = find.byIcon(Icons.mic_none_rounded);
final _cancelButton = find.byTooltip('Cancel recording');
final _pauseButton = find.byTooltip('Pause recording');
final _resumeButton = find.byTooltip('Continue recording');
final _sendButton = find.byTooltip('Send message');
final _clearButton = find.byTooltip('Clear recording');
final _composer = find.byType(TextField);

/// Records the fixture files in turn, each one when its segment is stopped.
class _FakeRecorder extends RecordPlatform {
  _FakeRecorder(this.tester) {
    final previous = RecordPlatform.instance;
    RecordPlatform.instance = this;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_pathProviderChannel, (call) async {
      await _lagBehindTheComposer();
      return directory.path;
    });
    addTearDown(() {
      RecordPlatform.instance = previous;
      messenger.setMockMethodCallHandler(_pathProviderChannel, null);
      directory.deleteSync(recursive: true);
    });
  }

  static const _pathProviderChannel = MethodChannel(
    'plugins.flutter.io/path_provider',
  );

  /// How long [waitUntil] waits for what only a hang would keep from happening;
  /// joining runs in an isolate, which a loaded machine can hold up for seconds.
  static const _hangGuard = Duration(minutes: 1);

  final WidgetTester tester;
  final Directory directory = Directory.systemTemp.createTempSync('voice');
  final List<String> calls = [];
  Completer<void>? startGate;
  Completer<void>? stopGate;
  Object? startError;
  String? _path;
  int _segments = 0;

  List<String> get files => [
    for (final file in directory.listSync()) file.path.split('/').last,
  ];

  @override
  Future<void> create(String recorderId) async {}

  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async =>
      true;

  @override
  Future<bool> isEncoderSupported(
    String recorderId,
    AudioEncoder encoder,
  ) async => encoder == AudioEncoder.opus;

  @override
  Future<void> start(
    String recorderId,
    RecordConfig config, {
    required String path,
  }) async {
    calls.add('start');
    await startGate?.future;
    if (startError case final error?) {
      throw error;
    }
    _path = path;
  }

  @override
  Future<String?> stop(String recorderId) async {
    calls.add('stop');
    await stopGate?.future;
    final fixture = _segments++ == 0 ? 'a.ogg' : 'b.ogg';
    final path = _path;
    if (path != null) {
      File('$_fixtures/$fixture').copySync(path);
    }
    return path;
  }

  @override
  Future<void> cancel(String recorderId) async => calls.add('cancel');

  @override
  Future<void> dispose(String recorderId) async {}

  @override
  Stream<RecordState> onStateChanged(String recorderId) => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  /// A continued recording shows as running before the recorder starts, and
  /// the path lookup is what separates the two. Keeping it slower than a step
  /// of [waitUntil] makes a test that takes one for the other fail every time,
  /// not only when the machine is busy.
  Future<void> _lagBehindTheComposer() {
    final answer = Completer<void>();
    Zone.root.createTimer(const Duration(milliseconds: 50), answer.complete);
    return answer.future;
  }

  /// Lets the page's file work, which runs outside the fake clock, finish.
  Future<void> waitFor(Finder finder) async {
    await waitUntil(finder.tryEvaluate);
  }

  Future<void> waitUntil(bool Function() condition) async {
    final waited = Stopwatch()..start();
    while (!condition() && waited.elapsed < _hangGuard) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(condition(), isTrue);
  }

  /// Goes past the shortest recording that counts.
  Future<void> talk() async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 350)),
    );
    await tester.pump();
  }

  Future<void> startLockedByMouse() async {
    final mouse = await tester.startGesture(
      tester.getCenter(_micButton),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.up();
    await tester.pump();
    await waitFor(_pauseButton);
  }

  Future<void> pauseAfterTalking() async {
    await startLockedByMouse();
    await talk();
    await tester.tap(_pauseButton);
    await waitFor(_resumeButton);
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// Continues the paused recording, up to the recorder really running: the
  /// pause button alone does not say so, the composer shows it ahead of that.
  Future<void> continueRecording() async {
    final startsBefore = calls.where((call) => call == 'start').length;
    await tester.tap(_resumeButton);
    await waitUntil(
      () => calls.where((call) => call == 'start').length > startsBefore,
    );
    await tester.pump();
  }

  /// Continues the paused recording, stuck in the starting recorder.
  Future<void> continueUntilStuckStarting() async {
    startGate = Completer();
    await continueRecording();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> waitForNothingLeft() async {
    await waitUntil(() => files.isEmpty && _micButton.tryEvaluate());
    await tester.pump(const Duration(milliseconds: 300));
    expect(_clearButton, findsNothing);
    expect(_cancelButton, findsNothing);
  }
}

Future<FakeNative> _openRoom(WidgetTester tester) async {
  final native = FakeNative(responses: chatRoomResponses);
  MeteorNative.instanceForTesting = native;
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Room',
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              FakeTimeline(messages: const []),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return native;
}

Future<void> _settleComposer(WidgetTester tester) =>
    tester.pump(const Duration(milliseconds: 300));

void main() {
  late FakeAudioPlatform audio;

  setUpAll(() {
    audio = FakeAudioPlatform();
    JustAudioPlatform.instance = audio;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.ryanheise.audio_session'),
          (_) async => null,
        );
  });

  setUp(resetVoicePlaybackForTesting);

  tearDown(() async {
    await resetVoicePlaybackForTesting();
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
    voiceJoinGateForTesting = null;
  });

  testWidgets('sliding up locks: letting go goes on recording, with send and '
      'cancel at hand', (tester) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.waitFor(find.text('Slide to cancel'));
    expect(find.text('Slide up to lock'), findsOneWidget);

    await finger.moveBy(const Offset(0, -80));
    await tester.pump();
    await finger.up();
    await _settleComposer(tester);

    expect(recorder.calls, ['start']);
    expect(_cancelButton, findsOneWidget);
    expect(_sendButton, findsOneWidget);
    expect(find.text('Slide to cancel'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('sliding left and letting go throws the recording away', (
    tester,
  ) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.waitFor(find.text('Slide to cancel'));
    await recorder.talk();
    await finger.moveBy(const Offset(-80, 0));
    await tester.pump();
    expect(find.text('Release to cancel'), findsOneWidget);

    await finger.up();
    await recorder.waitFor(_composer);
    await _settleComposer(tester);

    expect(_clearButton, findsNothing);
    expect(native.argsOf('send_audio'), isEmpty);
    await recorder.waitUntil(() => recorder.files.isEmpty);
  });

  testWidgets('past the cancel distance the hint swaps the lock for what '
      'letting go does, clear of the sliding button', (tester) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    tester.view.physicalSize = const Size(360, 720);
    await tester.pumpAndSettle();

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.waitFor(find.text('Slide up to lock'));
    await finger.moveBy(const Offset(-80, 0));
    await tester.pump();

    expect(find.text('Slide up to lock'), findsNothing);
    expect(
      tester.getBottomLeft(find.text('Release to cancel')).dy,
      lessThan(
        tester.getTopLeft(find.byIcon(Icons.delete_outline_rounded).first).dy,
      ),
    );
    await finger.up();
    await recorder.waitFor(_composer);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a finger that wanders a little still keeps the recording', (
    tester,
  ) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.waitFor(find.text('Slide to cancel'));
    await recorder.talk();
    await finger.moveBy(const Offset(-30, -25));
    await tester.pump();
    await finger.up();

    await recorder.waitFor(_clearButton);
    expect(find.byTooltip('Play'), findsOneWidget);
  });

  testWidgets('letting go before the recorder runs does not leave it running', (
    tester,
  ) async {
    final recorder = _FakeRecorder(tester)..startGate = Completer();
    await _openRoom(tester);

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    await finger.up();
    await tester.pump();
    recorder.startGate!.complete();

    await recorder.waitFor(find.text('Recording was too short.'));
    expect(recorder.calls, ['start', 'stop']);
  });

  testWidgets('send on a locked recording finishes and sends it', (
    tester,
  ) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();

    await tester.tap(_sendButton);
    await tester.pump();
    await recorder.waitUntil(() => native.argsOf('send_audio').isNotEmpty);

    final sent = native.argsOf('send_audio').single;
    expect(sent['mimeType'], 'audio/ogg');
    expect(
      sent['durationMillis'],
      _firstSegmentMillis,
      reason: 'the file says how long it plays, not the clock of the press',
    );
    await recorder.waitFor(_composer);
  });

  testWidgets('cancel on a locked recording throws it away', (tester) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();

    await tester.tap(_cancelButton);
    await recorder.waitFor(_micButton);
    await _settleComposer(tester);

    expect(_pauseButton, findsNothing);
    expect(native.argsOf('send_audio'), isEmpty);
  });

  testWidgets('pausing lets the recording play, continuing joins the next '
      'segment on, and sending sends the whole of it', (tester) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();

    await tester.tap(_pauseButton);
    await recorder.waitFor(_resumeButton);
    expect(recorder.calls, ['start', 'stop']);

    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    final pausedFile = recorder.files.single;
    await recorder.waitUntil(
      () => audio.players.any(
        (player) => player.loadedUri?.endsWith(pausedFile) ?? false,
      ),
    );

    await recorder.continueRecording();
    expect(recorder.calls, ['start', 'stop', 'start']);
    await recorder.talk();

    await tester.tap(_pauseButton);
    await recorder.waitFor(_resumeButton);
    expect(recorder.files, hasLength(1), reason: 'segments stay behind');
    final joined = File('${recorder.directory.path}/${recorder.files.single}');
    final joinedSize = joined.lengthSync();
    expect(
      joinedSize,
      greaterThan(File('$_fixtures/a.ogg').lengthSync()),
      reason: 'the second segment is in it',
    );

    await tester.tap(_sendButton);
    await recorder.waitUntil(() => native.argsOf('send_audio').isNotEmpty);
    final sent = native.argsOf('send_audio').single;
    expect(sent['sourcePath'], joined.path);
    expect(sent['durationMillis'], _joinedMillis);
  });

  testWidgets('a continued segment too short to count leaves what was there', (
    tester,
  ) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();
    await tester.tap(_pauseButton);
    await recorder.waitFor(_resumeButton);
    final paused = recorder.files.single;

    await recorder.continueRecording();
    await tester.tap(_pauseButton);
    await recorder.waitFor(_resumeButton);

    expect(find.text('Recording was too short.'), findsNothing);
    expect(recorder.files, [paused]);
  });

  group('while the recorder starts to continue', () {
    testWidgets('the composer already shows the running recording', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      await _openRoom(tester);
      await recorder.pauseAfterTalking();
      await recorder.continueUntilStuckStarting();

      expect(_cancelButton, findsOneWidget);
      expect(_clearButton, findsNothing);
      expect(_resumeButton, findsNothing);
      recorder.startGate!.complete();
      await recorder.waitFor(_pauseButton);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('cancelling leaves nothing, and no recorder running', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      final native = await _openRoom(tester);
      await recorder.pauseAfterTalking();
      await recorder.continueUntilStuckStarting();

      await tester.tap(_cancelButton);
      await tester.pump();
      recorder.startGate!.complete();

      await recorder.waitForNothingLeft();
      expect(recorder.calls, ['start', 'stop', 'start', 'stop']);
      expect(native.argsOf('send_audio'), isEmpty);
    });

    testWidgets('sending sends what was paused, once it has started', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      final native = await _openRoom(tester);
      await recorder.pauseAfterTalking();
      final paused = '${recorder.directory.path}/${recorder.files.single}';
      await recorder.continueUntilStuckStarting();

      await tester.tap(_sendButton);
      await tester.pump();
      expect(native.argsOf('send_audio'), isEmpty);
      recorder.startGate!.complete();

      await recorder.waitUntil(() => native.argsOf('send_audio').isNotEmpty);
      final sent = native.argsOf('send_audio').single;
      expect(sent['sourcePath'], paused);
      expect(sent['durationMillis'], _firstSegmentMillis);
      await recorder.waitForNothingLeft();
    });

    testWidgets('a recorder that fails to start gives the recording back', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      final native = await _openRoom(tester);
      await recorder.pauseAfterTalking();
      final paused = recorder.files.single;
      await recorder.continueUntilStuckStarting();

      recorder.startError = StateError('no microphone');
      recorder.startGate!.complete();

      await recorder.waitFor(_resumeButton);
      expect(recorder.files, [paused]);
      expect(_cancelButton, findsNothing);
      expect(native.argsOf('send_audio'), isEmpty);
    });
  });

  group('while the recorder stops', () {
    testWidgets('cancelling beats the pause that was on its way', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      await _openRoom(tester);
      await recorder.startLockedByMouse();
      await recorder.talk();
      recorder.stopGate = Completer();

      await tester.tap(_pauseButton);
      await tester.pump();
      await tester.tap(_cancelButton);
      await tester.pump();
      recorder.stopGate!.complete();

      await recorder.waitForNothingLeft();
    });

    testWidgets('cancelling beats the send that was on its way', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      final native = await _openRoom(tester);
      await recorder.startLockedByMouse();
      await recorder.talk();
      recorder.stopGate = Completer();

      await tester.tap(_sendButton);
      await tester.pump();
      await tester.tap(_cancelButton);
      await tester.pump();
      recorder.stopGate!.complete();

      await recorder.waitForNothingLeft();
      expect(native.argsOf('send_audio'), isEmpty);
    });

    testWidgets('sending takes over the pause, on the same stop', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      final native = await _openRoom(tester);
      await recorder.startLockedByMouse();
      await recorder.talk();
      recorder.stopGate = Completer();

      await tester.tap(_pauseButton);
      await tester.pump();
      await tester.tap(_sendButton);
      await tester.pump();
      recorder.stopGate!.complete();

      await recorder.waitUntil(() => native.argsOf('send_audio').isNotEmpty);
      expect(native.argsOf('send_audio'), hasLength(1));
      expect(recorder.calls, ['start', 'stop']);
      await recorder.waitForNothingLeft();
    });

    testWidgets('cancelling takes the segments of a continued one with it', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      await _openRoom(tester);
      await recorder.pauseAfterTalking();
      await recorder.continueRecording();
      await tester.pump(const Duration(milliseconds: 300));
      await recorder.talk();
      recorder.stopGate = Completer();

      await tester.tap(_pauseButton);
      await tester.pump();
      await tester.tap(_cancelButton);
      await tester.pump();
      recorder.stopGate!.complete();

      await recorder.waitForNothingLeft();
    });
  });

  group('while the segments are joined', () {
    Future<Completer<void>> stopAndWaitForJoin(
      WidgetTester tester,
      _FakeRecorder recorder,
      Finder ending,
    ) async {
      await recorder.pauseAfterTalking();
      await recorder.continueRecording();
      await tester.pump(const Duration(milliseconds: 300));
      await recorder.talk();

      final join = Completer<void>();
      voiceJoinGateForTesting = join.future;
      await tester.tap(ending);
      await recorder.waitUntil(() => recorder.files.length == 3);
      return join;
    }

    testWidgets('Escape throws away the segments and what they became', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      await _openRoom(tester);
      final join = await stopAndWaitForJoin(tester, recorder, _pauseButton);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      join.complete();

      await recorder.waitForNothingLeft();
    });

    testWidgets('cancelling stops the send that was waiting for the join', (
      tester,
    ) async {
      final recorder = _FakeRecorder(tester);
      final native = await _openRoom(tester);
      final join = await stopAndWaitForJoin(tester, recorder, _sendButton);

      await tester.tap(_cancelButton);
      await tester.pump();
      join.complete();

      await recorder.waitForNothingLeft();
      expect(native.argsOf('send_audio'), isEmpty);
    });
  });

  testWidgets('Escape cancels a locked recording', (tester) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();
    await _settleComposer(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await recorder.waitFor(_micButton);

    expect(native.argsOf('send_audio'), isEmpty);
  });

  testWidgets('Enter sends a locked recording', (tester) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();
    await _settleComposer(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await recorder.waitUntil(() => native.argsOf('send_audio').isNotEmpty);

    expect(native.argsOf('send_audio'), hasLength(1));
  });

  testWidgets('Escape clears a paused recording', (tester) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();
    await tester.tap(_pauseButton);
    await recorder.waitFor(_resumeButton);
    await _settleComposer(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await recorder.waitFor(_micButton);
    await _settleComposer(tester);

    expect(_resumeButton, findsNothing);
  });

  testWidgets('going to the background pauses on a phone', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);

    await recorder.waitUntil(() => recorder.files.isNotEmpty);
    expect(recorder.calls, ['start', 'stop']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await recorder.waitFor(_resumeButton);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('a desktop window going out of sight goes on recording', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    await recorder.startLockedByMouse();

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();

    expect(recorder.calls, ['start']);
    expect(_pauseButton, findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('leaving the chat cancels a running recording', (tester) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    await recorder.startLockedByMouse();

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );

    expect(recorder.calls, ['start', 'cancel']);
  });
}
