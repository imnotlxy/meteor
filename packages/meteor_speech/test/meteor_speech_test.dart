import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_speech/meteor_speech.dart';

const _channel = MethodChannel('cc.lxy.meteor/audio_transcription');
const _path = '/cache/voice.ogg';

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

  test(
    'sends where the recording is and returns the recognized text',
    () async {
      answer = (_) async => {'text': 'hello there'};

      final transcript = await MeteorSpeech.transcribe(
        '/cache/voice.ogg',
        mimeType: 'audio/ogg',
        localeIdentifier: 'zh-Hans',
      );

      expect(transcript, 'hello there');
      expect(calls.single.method, 'transcribeAudio');
      expect(calls.single.arguments, {
        'audioPath': '/cache/voice.ogg',
        'mimeType': 'audio/ogg',
        'localeIdentifier': 'zh-Hans',
      });
    },
  );

  test('a transcript carries no word on whether it is complete', () {
    final plugin = File(
      'darwin/meteor_speech/Sources/meteor_speech/MeteorSpeechPlugin.swift',
    ).readAsStringSync();

    expect(plugin, isNot(contains('mayBeIncomplete')));
    expect(plugin, contains('["text": text]'));
  });

  test('no answer means nothing was recognized', () async {
    answer = (_) async => null;
    expect(await MeteorSpeech.transcribe(_path), isEmpty);
  });

  test('platform error codes become typed errors', () async {
    const expected = {
      'permission_denied': SpeechTranscriptionError.permissionDenied,
      'speech_unavailable': SpeechTranscriptionError.speechUnavailable,
      'on_device_unsupported': SpeechTranscriptionError.onDeviceUnsupported,
      'dictation_disabled': SpeechTranscriptionError.dictationDisabled,
      'language_unsupported': SpeechTranscriptionError.languageUnsupported,
      'audio_unavailable': SpeechTranscriptionError.audioUnavailable,
      'unsupported_platform': SpeechTranscriptionError.failed,
      'transcription_failed': SpeechTranscriptionError.failed,
      'invalid_audio': SpeechTranscriptionError.failed,
    };
    for (final MapEntry(key: code, value: error) in expected.entries) {
      answer = (_) async =>
          throw PlatformException(code: code, message: 'because $code');
      await expectLater(
        MeteorSpeech.transcribe(_path),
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

  test('only an on-device model ever hears a recording', () {
    final plugin = File(
      'darwin/meteor_speech/Sources/meteor_speech/MeteorSpeechPlugin.swift',
    ).readAsStringSync();

    final refusal = RegExp(
      r'if let recognizer, '
      r'!recognizer\.supportsOnDeviceRecognition \{\s*'
      r'DispatchQueue\.main\.async \{\s*'
      r'result\(self\.onDeviceUnsupportedError\(\)\)\s*'
      r'\}\s*return\s*\}',
    ).firstMatch(plugin);

    expect(refusal, isNotNull);
    expect(plugin.indexOf('try RecognizableAudio('), greaterThan(refusal!.end));
    expect(plugin.indexOf('recognitionTask(with:'), greaterThan(refusal.end));
    expect(plugin, contains('requiresOnDeviceRecognition = true'));
    expect(plugin, isNot(contains('requiresOnDeviceRecognition = false')));
    expect(plugin, isNot(contains('allowServer')));
  });
}
