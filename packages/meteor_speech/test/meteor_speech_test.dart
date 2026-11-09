import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_speech/meteor_speech.dart';

const _channel = MethodChannel('cc.lxy.meteor/audio_transcription');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) answer;

  setUp(() {
    calls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) {
          calls.add(call);
          return answer(call);
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  test('sends the recording and returns the recognized text', () async {
    answer = (_) async => {'text': 'hello there', 'mayBeIncomplete': true};
    final audio = Uint8List.fromList([1, 2, 3]);

    final transcript = await MeteorSpeech.transcribe(
      audio,
      mimeType: 'audio/ogg',
      duration: const Duration(seconds: 90),
      localeIdentifier: 'zh-Hans',
      allowServer: true,
    );

    expect(transcript.text, 'hello there');
    expect(transcript.mayBeIncomplete, isTrue);
    expect(calls.single.method, 'transcribeAudio');
    expect(calls.single.arguments, {
      'audioBytes': audio,
      'mimeType': 'audio/ogg',
      'durationMillis': 90000,
      'localeIdentifier': 'zh-Hans',
      'allowServer': true,
    });
  });

  test('audio stays on the device unless the server is allowed', () async {
    answer = (_) async => {'text': '', 'mayBeIncomplete': false};
    await MeteorSpeech.transcribe(Uint8List(1));
    expect((calls.single.arguments as Map)['allowServer'], isFalse);
  });

  test('an unknown duration stays unknown to the plugin', () async {
    answer = (_) async => {'text': '', 'mayBeIncomplete': false};
    await MeteorSpeech.transcribe(Uint8List(1));
    expect((calls.single.arguments as Map)['durationMillis'], isNull);
  });

  test('the length limit applies with and without the server', () {
    final plugin = File(
      'darwin/meteor_speech/Sources/meteor_speech/MeteorSpeechPlugin.swift',
    ).readAsStringSync();

    final limitCheck = RegExp(
      r'let mayExceedLimit = SpeechRecognitionLimit\.mayCutShort\(\s*'
      r'reported: reportedDuration,\s*'
      r'measured: \{ self\.duration\(of: fileURL\) \}\s*\)',
    );

    expect(plugin, contains(limitCheck));
    expect(plugin, contains('mayBeIncomplete: mayExceedLimit'));
  });

  test('no answer means nothing was recognized', () async {
    answer = (_) async => null;
    expect((await MeteorSpeech.transcribe(Uint8List(1))).text, isEmpty);
  });

  test('platform error codes become typed errors', () async {
    const expected = {
      'permission_denied': SpeechTranscriptionError.permissionDenied,
      'speech_unavailable': SpeechTranscriptionError.speechUnavailable,
      'on_device_unsupported': SpeechTranscriptionError.onDeviceUnsupported,
      'dictation_disabled': SpeechTranscriptionError.dictationDisabled,
      'language_unsupported': SpeechTranscriptionError.languageUnsupported,
      'unsupported_platform': SpeechTranscriptionError.unsupportedPlatform,
      'transcription_failed': SpeechTranscriptionError.failed,
      'write_failed': SpeechTranscriptionError.failed,
      'invalid_audio': SpeechTranscriptionError.failed,
    };
    for (final MapEntry(key: code, value: error) in expected.entries) {
      answer = (_) async =>
          throw PlatformException(code: code, message: 'because $code');
      await expectLater(
        MeteorSpeech.transcribe(Uint8List(1)),
        throwsA(
          isA<SpeechTranscriptionException>()
              .having((e) => e.error, 'error', error)
              .having((e) => e.message, 'message', 'because $code'),
        ),
      );
    }
  });

  test('is offered on iOS and macOS only', () {
    for (final platform in TargetPlatform.values) {
      debugDefaultTargetPlatformOverride = platform;
      expect(
        MeteorSpeech.isSupported,
        platform == TargetPlatform.iOS || platform == TargetPlatform.macOS,
      );
    }
    debugDefaultTargetPlatformOverride = null;
  });

  test('audio stays out of a recognition task without an on-device model', () {
    final plugin = File(
      'darwin/meteor_speech/Sources/meteor_speech/MeteorSpeechPlugin.swift',
    ).readAsStringSync();

    final refusal = RegExp(
      r'if let recognizer, !allowServer, '
      r'!recognizer\.supportsOnDeviceRecognition \{\s*'
      r'DispatchQueue\.main\.async \{\s*'
      r'result\(self\.onDeviceUnsupportedError\(\)\)\s*'
      r'\}\s*return\s*\}',
    ).firstMatch(plugin);

    expect(refusal, isNotNull);
    expect(plugin.indexOf('data.write('), greaterThan(refusal!.end));
    expect(plugin.indexOf('recognitionTask(with:'), greaterThan(refusal.end));
    expect(plugin, contains('requiresOnDeviceRecognition = !allowServer'));
  });
}
