import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_speech/meteor_speech.dart';

const _channel = MethodChannel('meteor/audio_transcription');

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
    answer = (_) async => 'hello there';
    final audio = Uint8List.fromList([1, 2, 3]);

    final text = await MeteorSpeech.transcribe(
      audio,
      mimeType: 'audio/ogg',
      localeIdentifier: 'zh-CN',
    );

    expect(text, 'hello there');
    expect(calls.single.method, 'transcribeAudio');
    expect(calls.single.arguments, {
      'audioBytes': audio,
      'mimeType': 'audio/ogg',
      'localeIdentifier': 'zh-CN',
    });
  });

  test('no answer means nothing was recognized', () async {
    answer = (_) async => null;
    expect(await MeteorSpeech.transcribe(Uint8List(1)), isEmpty);
  });

  test('platform error codes become typed errors', () async {
    const expected = {
      'permission_denied': SpeechTranscriptionError.permissionDenied,
      'speech_unavailable': SpeechTranscriptionError.speechUnavailable,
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
}
