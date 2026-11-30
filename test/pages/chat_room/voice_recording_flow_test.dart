import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor/services/chat_sounds.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:record_platform_interface/record_platform_interface.dart';

import '../../support/fake_audio.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/immediate_disk.dart';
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
///
/// Every step the page takes is over with a pump of the fake clock, except
/// for measuring and joining the recordings, which goes to real isolates on
/// the real fixtures: [answerIsolates] waits for exactly those. The page's
/// stopwatch runs on the fake clock, so only [talk] makes a recording long
/// enough to count, however busy the machine is.
class _FakeRecorder extends RecordPlatform {
  _FakeRecorder(this.tester) {
    final previous = RecordPlatform.instance;
    RecordPlatform.instance = this;
    useImmediateDisk(directory.path);
    runVoiceIsolateForTesting = _runIsolate;
    voiceStopwatchForTesting = () => _FakeClockStopwatch(tester.binding);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_pathProviderChannel, (call) async {
      await Future<void>.delayed(_pathLookup);
      return directory.path;
    });
    addTearDown(() {
      RecordPlatform.instance = previous;
      runVoiceIsolateForTesting = null;
      voiceStopwatchForTesting = null;
      messenger.setMockMethodCallHandler(_pathProviderChannel, null);
      directory.deleteSync(recursive: true);
    });
  }

  static const _pathProviderChannel = MethodChannel(
    'plugins.flutter.io/path_provider',
  );

  /// A continued recording shows as running before the recorder starts, and
  /// the path lookup is what separates the two: taking time on the fake
  /// clock, it lets a test see the composer ahead of the recorder.
  static const _pathLookup = Duration(milliseconds: 50);

  /// Past the shortest recording that counts.
  static const _talking = Duration(milliseconds: 350);

  final WidgetTester tester;
  final Directory directory = Directory.systemTemp.createTempSync('voice');
  final List<String> calls = [];
  final List<({AudioEncoder encoder, String path})> starts = [];
  final List<Future<void>> _isolates = [];
  Completer<void>? startGate;
  Completer<void>? stopGate;
  Object? startError;
  String? _path;
  int _segments = 0;

  List<String> get files => [
    for (final file in directory.listSync()) file.path.split('/').last,
  ];

  int get _starts => calls.where((call) => call == 'start').length;

  /// Runs [work] in a real isolate, outside the fake zone so that the test
  /// can wait for its answer on the real event loop.
  Future<R> _runIsolate<R>(FutureOr<R> Function() work) {
    final answer = Zone.root.run(() => Isolate.run(work));
    _isolates.add(
      Zone.root.run(() => answer.then<void>((_) {}, onError: (_) {})),
    );
    return answer;
  }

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
    starts.add((encoder: config.encoder, path: path));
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

  /// Lets the page look up where to record and start the recorder.
  Future<void> startRecorder() async {
    final startsBefore = _starts;
    await tester.pump();
    await tester.pump(_pathLookup);
    expect(_starts, startsBefore + 1, reason: 'the recorder starts');
  }

  /// Waits for the isolates that measure or join what the page just stopped,
  /// and lets the page take their answers.
  Future<void> answerIsolates() async {
    await tester.pump();
    await tester.pump(_pathLookup);
    expect(_isolates, isNotEmpty, reason: 'the page works on a recording');
    final running = [..._isolates];
    _isolates.clear();
    await tester.runAsync(() => Future.wait(running));
    await tester.pump();
  }

  /// Goes past the shortest recording that counts.
  Future<void> talk() => tester.pump(_talking);

  Future<void> startLockedByMouse() async {
    final mouse = await tester.startGesture(
      tester.getCenter(_micButton),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.up();
    await startRecorder();
    expect(_pauseButton, findsOneWidget);
  }

  Future<void> pauseAfterTalking() async {
    await startLockedByMouse();
    await talk();
    await tester.tap(_pauseButton);
    await answerIsolates();
    expect(_resumeButton, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// Continues the paused recording, up to the recorder really running: the
  /// pause button alone does not say so, the composer shows it ahead of that.
  Future<void> continueRecording() async {
    final startsBefore = _starts;
    await tester.tap(_resumeButton);
    await tester.pump();
    expect(_pauseButton, findsOneWidget);
    expect(_starts, startsBefore, reason: 'the path is still looked up');
    await startRecorder();
  }

  /// Continues the paused recording, stuck in the starting recorder.
  Future<void> continueUntilStuckStarting() async {
    startGate = Completer();
    await continueRecording();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> expectNothingLeft() async {
    await tester.pump();
    expect(files, isEmpty);
    expect(_micButton, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(_clearButton, findsNothing);
    expect(_cancelButton, findsNothing);
  }
}

/// A stopwatch on the test's fake clock.
class _FakeClockStopwatch implements Stopwatch {
  _FakeClockStopwatch(this._binding);

  final TestWidgetsFlutterBinding _binding;
  DateTime? _started;
  Duration _stopped = Duration.zero;

  @override
  void start() => _started ??= _binding.clock.now();

  @override
  void stop() {
    _stopped = elapsed;
    _started = null;
  }

  @override
  Duration get elapsed => switch (_started) {
    final started? => _stopped + _binding.clock.now().difference(started),
    null => _stopped,
  };

  @override
  bool get isRunning => _started != null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeChatSoundOutput implements ChatSoundOutput {
  final played = <ChatSound>[];

  @override
  void prepare() {}

  @override
  void play(ChatSound sound) => played.add(sound);

  @override
  void dispose() {}
}

Future<FakeNative> _openRoom(
  WidgetTester tester, {
  FakeTimeline? timeline,
  ChatSoundOutput? sounds,
}) async {
  final native = FakeNative(responses: chatRoomResponses);
  MeteorNative.instanceForTesting = native;
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  Widget app = MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: ChatRoomPage(
      roomId: _roomId,
      roomName: 'Room',
      timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
          timeline ?? FakeTimeline(messages: const []),
    ),
  );
  if (sounds != null) {
    app = ChatSoundsScope(
      sounds: ChatSounds(
        settings: settings,
        output: sounds,
        isOccupied: () => false,
      ),
      child: app,
    );
  }
  await tester.pumpWidget(AppSettingsScope(controller: settings, child: app));
  await tester.pumpAndSettle();
  return native;
}

Future<void> _settleComposer(WidgetTester tester) =>
    tester.pump(const Duration(milliseconds: 300));

void main() {
  late FakeAudioPlatform audio;

  final platformAudio = JustAudioPlatform.instance;
  tearDownAll(() => JustAudioPlatform.instance = platformAudio);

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
    await recorder.startRecorder();
    expect(find.text('Slide to cancel'), findsOneWidget);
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

  testWidgets('letting go while the locked recording swaps the record button '
      'for the send button changes nothing', (tester) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.startRecorder();
    await finger.moveBy(const Offset(0, -80));
    await tester.pump();
    await tester.pump(Durations.short3 ~/ 2);
    expect(_sendButton, findsOneWidget);
    expect(_micButton, findsOneWidget, reason: 'it is still on its way out');

    await finger.up();
    await _settleComposer(tester);

    expect(recorder.calls, ['start']);
    expect(_micButton, findsNothing);
    expect(_sendButton, findsOneWidget);
    expect(_cancelButton, findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a press that holds a recording keeps its button whatever the '
      'text does meanwhile, and ends on it', (tester) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    final text = tester.widget<TextField>(_composer).controller!;

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.startRecorder();
    text.text = 'typed meanwhile';
    await tester.pump();
    await tester.pump(Durations.short3);
    expect(_sendButton, findsNothing);
    expect(find.text('Slide to cancel'), findsOneWidget);

    await recorder.talk();
    await finger.up();
    await recorder.answerIsolates();

    expect(recorder.calls, ['start', 'stop']);
    expect(_clearButton, findsOneWidget);
  });

  testWidgets('sliding left and letting go throws the recording away', (
    tester,
  ) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.startRecorder();
    expect(find.text('Slide to cancel'), findsOneWidget);
    await recorder.talk();
    await finger.moveBy(const Offset(-80, 0));
    await tester.pump();
    expect(find.text('Release to cancel'), findsOneWidget);

    await finger.up();
    await tester.pump();
    expect(_composer, findsOneWidget);
    await _settleComposer(tester);

    expect(_clearButton, findsNothing);
    expect(native.argsOf('send_audio'), isEmpty);
    expect(recorder.files, isEmpty);
  });

  testWidgets('past the cancel distance the hint swaps the lock for what '
      'letting go does, clear of the sliding button', (tester) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    tester.view.physicalSize = const Size(360, 720);
    await tester.pumpAndSettle();

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.startRecorder();
    expect(find.text('Slide up to lock'), findsOneWidget);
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
    await tester.pump();
    expect(_composer, findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a finger that wanders a little still keeps the recording', (
    tester,
  ) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.startRecorder();
    await recorder.talk();
    await finger.moveBy(const Offset(-30, -25));
    await tester.pump();
    await finger.up();
    await recorder.answerIsolates();

    expect(_clearButton, findsOneWidget);
    expect(find.byTooltip('Play'), findsOneWidget);
  });

  testWidgets('letting go before the recorder runs does not leave it running', (
    tester,
  ) async {
    final recorder = _FakeRecorder(tester)..startGate = Completer();
    await _openRoom(tester);

    final finger = await tester.startGesture(tester.getCenter(_micButton));
    await recorder.startRecorder();
    await finger.up();
    await tester.pump();
    recorder.startGate!.complete();
    await tester.pump();
    // The messenger puts a snack bar up on the frame after it was asked for.
    await tester.pump();

    expect(find.text('Recording was too short.'), findsOneWidget);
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
    await recorder.answerIsolates();

    final sent = native.argsOf('send_audio').single;
    expect(sent['mimeType'], 'audio/ogg');
    expect(
      sent['durationMillis'],
      _firstSegmentMillis,
      reason: 'the file says how long it plays, not the clock of the press',
    );
    expect(_composer, findsOneWidget);
  });

  testWidgets('the chat sounds keep quiet while the user records', (
    tester,
  ) async {
    ChatMessage message(String id, int minute) => ChatMessage(
      id: id,
      eventId: '\$$id',
      senderId: '@bob:localhost',
      senderName: 'Bob',
      body: id,
      timestamp: DateTime(2026, 1, 1, 10, minute),
    );
    final recorder = _FakeRecorder(tester);
    final timeline = FakeTimeline(messages: [message('a', 0)]);
    final sounds = _FakeChatSoundOutput();
    await _openRoom(tester, timeline: timeline, sounds: sounds);
    await recorder.startLockedByMouse();
    await recorder.talk();

    timeline.replaceMessages([message('a', 0), message('b', 1)]);
    await tester.pump();
    expect(sounds.played, isEmpty);

    await tester.tap(_cancelButton);
    await _settleComposer(tester);
    timeline.replaceMessages([
      message('a', 0),
      message('b', 1),
      message('c', 2),
    ]);
    await tester.pump();
    expect(sounds.played, [ChatSound.receive]);
  });

  testWidgets('cancel on a locked recording throws it away', (tester) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();

    await tester.tap(_cancelButton);
    await tester.pump();
    expect(_micButton, findsOneWidget);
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
    await recorder.answerIsolates();
    expect(_resumeButton, findsOneWidget);
    expect(recorder.calls, ['start', 'stop']);

    final pausedFile = recorder.files.single;
    final press = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.play_arrow_rounded)),
    );
    // Playback starts on the real event loop, where the player loads the file
    // without waiting for the fake clock.
    await tester.runAsync(() async {
      await press.up();
      await audio.loadOf((uri) => uri.endsWith(pausedFile));
    });
    await _settleComposer(tester);

    await recorder.continueRecording();
    expect(recorder.calls, ['start', 'stop', 'start']);
    await recorder.talk();

    await tester.tap(_pauseButton);
    await recorder.answerIsolates();
    expect(_resumeButton, findsOneWidget);
    expect(recorder.files, hasLength(1), reason: 'segments stay behind');
    final joined = File('${recorder.directory.path}/${recorder.files.single}');
    final joinedSize = joined.lengthSync();
    expect(
      joinedSize,
      greaterThan(File('$_fixtures/a.ogg').lengthSync()),
      reason: 'the second segment is in it',
    );

    await tester.tap(_sendButton);
    await tester.pump();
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
    await recorder.answerIsolates();
    final paused = recorder.files.single;

    await recorder.continueRecording();
    await tester.tap(_pauseButton);
    await tester.pump();

    expect(_resumeButton, findsOneWidget);
    expect(find.text('Recording was too short.'), findsNothing);
    expect(recorder.files, [paused]);
  });

  testWidgets('pausing and continuing faster than the composer fades keeps '
      'the recording, ready to send', (tester) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();
    await tester.tap(_pauseButton);
    await recorder.answerIsolates();
    final paused = recorder.files.single;

    for (var i = 0; i < 2; i++) {
      await recorder.continueRecording();
      await tester.tap(_pauseButton);
      await tester.pump();
      expect(_resumeButton, findsOneWidget);
    }
    await _settleComposer(tester);

    expect(recorder.files, [paused]);
    await tester.tap(_sendButton);
    await tester.pump();
    final sent = native.argsOf('send_audio').single;
    expect(sent['sourcePath'], '${recorder.directory.path}/$paused');
    expect(sent['durationMillis'], _firstSegmentMillis);
  });

  testWidgets('tapping the microphone again before the composer has faded '
      'back to the text field', (tester) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);

    for (var i = 0; i < 2; i++) {
      await recorder.startLockedByMouse();
      await tester.tap(_pauseButton);
      await tester.pump();
      expect(_composer, findsWidgets);
    }
    await _settleComposer(tester);

    expect(_micButton, findsOneWidget);
    expect(recorder.files, isEmpty);
    expect(native.argsOf('send_audio'), isEmpty);
  });

  group('the shortest recording that counts', () {
    Future<void> recordFor(
      WidgetTester tester,
      _FakeRecorder recorder,
      Duration talking,
    ) async {
      await recorder.startLockedByMouse();
      await tester.pump(talking);
      await tester.tap(_pauseButton);
      await tester.pump();
    }

    testWidgets('is not 299 ms', (tester) async {
      final recorder = _FakeRecorder(tester);
      await _openRoom(tester);
      await recordFor(tester, recorder, const Duration(milliseconds: 299));
      await tester.pump();

      expect(find.text('Recording was too short.'), findsOneWidget);
      expect(recorder.files, isEmpty);
    });

    testWidgets('is 300 ms', (tester) async {
      final recorder = _FakeRecorder(tester);
      await _openRoom(tester);
      await recordFor(tester, recorder, const Duration(milliseconds: 300));
      await recorder.answerIsolates();

      expect(_resumeButton, findsOneWidget);
      expect(recorder.files, hasLength(1));
    });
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
      await tester.pump();
      expect(_pauseButton, findsOneWidget);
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

      await recorder.expectNothingLeft();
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
      await tester.pump();

      final sent = native.argsOf('send_audio').single;
      expect(sent['sourcePath'], paused);
      expect(sent['durationMillis'], _firstSegmentMillis);
      await recorder.expectNothingLeft();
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
      await tester.pump();

      expect(_resumeButton, findsOneWidget);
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

      await recorder.expectNothingLeft();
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

      await recorder.expectNothingLeft();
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
      await recorder.answerIsolates();

      expect(native.argsOf('send_audio'), hasLength(1));
      expect(recorder.calls, ['start', 'stop']);
      await recorder.expectNothingLeft();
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

      await recorder.expectNothingLeft();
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
      await recorder.answerIsolates();
      expect(recorder.files, hasLength(3), reason: 'joined, not yet tidied');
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

      await recorder.expectNothingLeft();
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

      await recorder.expectNothingLeft();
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
    await _settleComposer(tester);

    expect(_micButton, findsOneWidget);
    expect(native.argsOf('send_audio'), isEmpty);
  });

  testWidgets('Enter sends a locked recording', (tester) async {
    final recorder = _FakeRecorder(tester);
    final native = await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();
    await _settleComposer(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await recorder.answerIsolates();

    expect(native.argsOf('send_audio'), hasLength(1));
  });

  testWidgets('Escape clears a paused recording', (tester) async {
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();
    await tester.tap(_pauseButton);
    await recorder.answerIsolates();
    expect(_resumeButton, findsOneWidget);
    await _settleComposer(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _settleComposer(tester);

    expect(_resumeButton, findsNothing);
  });

  testWidgets(
    'records Opus where the recorder has it',
    (tester) async {
      final recorder = _FakeRecorder(tester);
      await _openRoom(tester);
      await recorder.startLockedByMouse();

      expect(recorder.starts.single.encoder, AudioEncoder.opus);
      expect(recorder.starts.single.path, endsWith('.ogg'));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.linux,
      TargetPlatform.windows,
    }),
  );

  testWidgets(
    "records AAC on Apple's systems",
    (tester) async {
      final recorder = _FakeRecorder(tester);
      await _openRoom(tester);
      await recorder.startLockedByMouse();

      expect(recorder.starts.single.encoder, AudioEncoder.aacLc);
      expect(recorder.starts.single.path, endsWith('.m4a'));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.macOS}),
  );

  testWidgets('going to the background pauses on a phone', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final recorder = _FakeRecorder(tester);
    await _openRoom(tester);
    await recorder.startLockedByMouse();
    await recorder.talk();

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);

    await recorder.answerIsolates();
    expect(recorder.calls, ['start', 'stop']);
    expect(recorder.files, hasLength(1));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(_resumeButton, findsOneWidget);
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
    await tester.pump();

    expect(recorder.calls, ['start', 'cancel']);
  });
}
