/// Transcribes voice messages with the system speech recognizer, which only
/// iOS and macOS offer.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Why the system could not transcribe a recording.
enum SpeechTranscriptionError {
  permissionDenied,

  /// No recognizer for the language, or it cannot be used right now.
  speechUnavailable,
  unsupportedPlatform,

  /// Anything else; [SpeechTranscriptionException.message] says what.
  failed,
}

class SpeechTranscriptionException implements Exception {
  final SpeechTranscriptionError error;

  /// The platform's own explanation, in the system language.
  final String? message;

  const SpeechTranscriptionException(this.error, [this.message]);

  @override
  String toString() => 'SpeechTranscriptionException(${error.name}, $message)';
}

class MeteorSpeech {
  MeteorSpeech._();

  static const MethodChannel _channel = MethodChannel(
    'meteor/audio_transcription',
  );

  static bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  /// The text spoken in [audio], empty when nothing was recognized. Throws
  /// [SpeechTranscriptionException] when the recognizer fails.
  static Future<String> transcribe(
    Uint8List audio, {
    String? mimeType,
    String? localeIdentifier,
  }) async {
    try {
      return await _channel.invokeMethod<String>('transcribeAudio', {
            'audioBytes': audio,
            'mimeType': mimeType,
            'localeIdentifier': localeIdentifier,
          }) ??
          '';
    } on PlatformException catch (error) {
      throw SpeechTranscriptionException(_errorOf(error.code), error.message);
    }
  }

  static SpeechTranscriptionError _errorOf(String code) => switch (code) {
    'permission_denied' => SpeechTranscriptionError.permissionDenied,
    'speech_unavailable' => SpeechTranscriptionError.speechUnavailable,
    'unsupported_platform' => SpeechTranscriptionError.unsupportedPlatform,
    _ => SpeechTranscriptionError.failed,
  };
}
