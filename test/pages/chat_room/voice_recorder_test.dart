import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:record_platform_interface/record_platform_interface.dart';

import '../../support/builders.dart';
import '../../support/chat_room_parts.dart';
import '../../support/fake_native.dart';

/// A recorder that writes a few bytes where it was told to record once it
/// is stopped, unless told to leave the file empty.
class _FakeRecorder extends RecordPlatform {
  bool hasMicrophone = true;
  Object? startError;
  bool recordsNothing = false;
  Completer<void>? stopGate;
  final List<String> calls = [];
  String? _path;

  @override
  Future<void> create(String recorderId) async {}

  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async =>
      hasMicrophone;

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
    if (startError case final error?) {
      throw error;
    }
    _path = path;
  }

  @override
  Future<String?> stop(String recorderId) async {
    calls.add('stop');
    await stopGate?.future;
    final path = _path;
    if (path != null) {
      File(path).writeAsBytesSync(recordsNothing ? const [] : const [1, 2, 3]);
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
}

/// A clock the test sets, for how long the user spoke.
class _SetStopwatch implements Stopwatch {
  _SetStopwatch(this.elapsed);

  @override
  Duration elapsed;

  @override
  dynamic noSuchMethod(Invocation invocation) {}
}

const _pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

/// The recorder of voice messages runs with no page around it: starting,
/// cancelling and sending go through the same callbacks the compose bar
/// calls, and what the user is told comes out of the stand-in for the page.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeNative native;
  late FakeChatRoomEffects effects;
  late _FakeRecorder recorder;
  late Directory directory;
  late Duration spoken;

  setUp(() {
    native = FakeNative(responses: chatRoomResponses);
    MeteorNative.instanceForTesting = native;
    effects = FakeChatRoomEffects();
    recorder = _FakeRecorder();
    directory = Directory.systemTemp.createTempSync('voice_recorder');
    spoken = const Duration(seconds: 2);
    voiceStopwatchForTesting = () => _SetStopwatch(spoken);
    measureVoiceRecordingForTesting = (path) async => spoken;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          _pathProviderChannel,
          (call) async => directory.path,
        );
  });
  tearDown(() {
    closeChatRoomParts();
    MeteorNative.instanceForTesting = null;
    voiceStopwatchForTesting = null;
    measureVoiceRecordingForTesting = null;
    ComposerDraftRegistry.instance.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_pathProviderChannel, null);
    directory.deleteSync(recursive: true);
  });

  /// Waits for what the recorder does on disk and in the hub, which takes
  /// the event loop some turns.
  Future<void> until(bool Function() isDone) async {
    for (var turn = 0; turn < 400 && !isDone(); turn++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(isDone(), isTrue);
  }

  List<String> recordings() => [
    for (final file in directory.listSync()) file.path.split('/').last,
  ];

  Future<ChatRoomParts> recordLocked({bool disposesAtEnd = true}) async {
    final parts = openChatRoomParts(
      effects: effects,
      recorder: recorder,
      disposesAtEnd: disposesAtEnd,
    );
    await parts.voiceRecorder.composer.onStart(locked: true);
    return parts;
  }

  test('starts recording, locked, and tells its listeners', () async {
    final parts = openChatRoomParts(effects: effects, recorder: recorder);
    var notified = 0;
    parts.voiceRecorder.addListener(() => notified++);

    await parts.voiceRecorder.composer.onStart(locked: true);

    expect(recorder.calls, ['start']);
    expect(parts.voiceRecorder.stage, VoiceRecordingStage.locked);
    expect(parts.voiceRecorder.isRecording, isTrue);
    expect(notified, 1);
    expect(effects.failures, isEmpty);
  });

  test('does not start over text the composer holds', () async {
    final parts = openChatRoomParts(effects: effects, recorder: recorder);
    parts.composer.textController.text = 'half a sentence';

    await parts.voiceRecorder.composer.onStart(locked: true);

    expect(recorder.calls, isEmpty);
    expect(parts.voiceRecorder.isRecording, isFalse);
  });

  test('says so when there is no microphone to use', () async {
    recorder.hasMicrophone = false;
    final parts = openChatRoomParts(effects: effects, recorder: recorder);

    await parts.voiceRecorder.composer.onStart(locked: true);

    expect(recorder.calls, isEmpty);
    expect(parts.voiceRecorder.isRecording, isFalse);
    expect(
      effects.failures.single.failure,
      RoomFailure.microphonePermissionRequired,
    );
  });

  test('says why the recorder did not start', () async {
    recorder.startError = StateError('no device');
    final parts = openChatRoomParts(effects: effects, recorder: recorder);

    await parts.voiceRecorder.composer.onStart(locked: true);

    final failure = effects.failures.single;
    expect(failure.failure, RoomFailure.startRecording);
    expect(failure.details, contains('no device'));
    expect(parts.voiceRecorder.isRecording, isFalse);
  });

  test('pausing keeps what was said for the composer to send', () async {
    final parts = await recordLocked();

    await parts.voiceRecorder.composer.onFinish();

    final pending = parts.voiceRecorder.pending!;
    expect(parts.voiceRecorder.isRecording, isFalse);
    expect(pending.duration, spoken);
    expect(pending.mimeType, 'audio/ogg');
    expect(recordings(), [pending.fileName]);
    expect(native.argsOf('send_audio'), isEmpty);
  });

  test('cancelling leaves nothing behind and says nothing', () async {
    final parts = await recordLocked();

    await parts.voiceRecorder.composer.onFinish(discard: true);

    expect(parts.voiceRecorder.isRecording, isFalse);
    expect(parts.voiceRecorder.pending, isNull);
    expect(recordings(), isEmpty);
    expect(effects.failures, isEmpty);
    expect(native.argsOf('send_audio'), isEmpty);
  });

  test('a press too short to say anything is dropped, and says so', () async {
    spoken = const Duration(milliseconds: 100);
    final parts = await recordLocked();

    await parts.voiceRecorder.composer.onFinish();

    expect(parts.voiceRecorder.pending, isNull);
    expect(recordings(), isEmpty);
    expect(effects.failures.single.failure, RoomFailure.recordingTooShort);
  });

  test('sending from the recording sends it as a reply to the message '
      'replied to, and ends that reply', () async {
    final parts = await recordLocked();
    parts.composer.replyTo(chatMessage(id: 'm1', eventId: r'$m1'));

    parts.composer.submit();
    await until(() => parts.composer.replyingToMessage == null);

    final sent = native.argsOf('send_audio').single;
    expect(sent['durationMillis'], spoken.inMilliseconds);
    expect(sent['replyToEventId'], r'$m1');
    expect(sent['mimeType'], 'audio/ogg');
    expect(parts.voiceRecorder.pending, isNull);
    expect(parts.composer.replyingToMessage, isNull);
    expect(effects.failures, isEmpty);
  });

  test('a recording that could not be queued stays to be sent again, and '
      'the user is told', () async {
    final parts = await recordLocked();
    await parts.voiceRecorder.composer.onFinish();
    final pending = parts.voiceRecorder.pending!;
    native.responses['send_audio'] = commandFailure('offline');

    await parts.voiceRecorder.sendPending();

    final failure = effects.failures.single;
    expect(failure.failure, RoomFailure.sendRecording);
    expect(failure.error?.details, 'offline');
    expect(parts.voiceRecorder.pending, same(pending));
    expect(recordings(), [pending.fileName]);

    native.responses.remove('send_audio');
    await parts.voiceRecorder.sendPending();
    expect(parts.voiceRecorder.pending, isNull);
    expect(native.argsOf('send_audio'), hasLength(2));
  });

  test('clearing the paused recording deletes it', () async {
    final parts = await recordLocked();
    await parts.voiceRecorder.composer.onFinish();
    expect(recordings(), hasLength(1));

    parts.voiceRecorder.composer.onClearPending();
    await until(() => recordings().isEmpty);

    expect(parts.voiceRecorder.pending, isNull);
    expect(recordings(), isEmpty);
  });

  test('a recording still stopping when the parts go is deleted without a '
      'word', () async {
    spoken = const Duration(milliseconds: 100);
    final parts = await recordLocked(disposesAtEnd: false);
    recorder.stopGate = Completer();
    final finishing = parts.voiceRecorder.composer.onFinish();
    await pumpEventQueue();

    parts.dispose(keepTimelineOpen: false);
    recorder.stopGate!.complete();
    await finishing;
    await until(() => recordings().isEmpty);

    expect(effects.failures, isEmpty);
  });
}
