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

  /// The recognizer cannot handle the language without Apple's servers.
  onDeviceUnsupported,

  /// On-device recognition is switched off along with system Dictation.
  dictationDisabled,

  /// The system has no recognizer for the language at all.
  languageUnsupported,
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

/// What the recognizer heard in a recording.
class SpeechTranscript {
  /// Empty when nothing was recognized.
  final String text;

  /// Recognition stopped early, or the recording was past the one minute
  /// Apple documents for a recognition request, on device or on its servers.
  final bool mayBeIncomplete;

  const SpeechTranscript(this.text, {this.mayBeIncomplete = false});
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

  /// Recognizes what is spoken in [audio], in the language of the BCP 47
  /// [localeIdentifier], or the system's when omitted. The audio stays on the
  /// device unless [allowServer] is set. [duration] is how long the recording
  /// is said to be, needed for formats the platform cannot measure itself.
  /// Throws [SpeechTranscriptionException] when the recognizer fails.
  static Future<SpeechTranscript> transcribe(
    Uint8List audio, {
    String? mimeType,
    Duration? duration,
    String? localeIdentifier,
    bool allowServer = false,
  }) async {
    try {
      final result = await _channel.invokeMapMethod<String, Object?>(
        'transcribeAudio',
        {
          'audioBytes': audio,
          'mimeType': mimeType,
          'durationMillis': duration?.inMilliseconds,
          'localeIdentifier': localeIdentifier,
          'allowServer': allowServer,
        },
      );
      return SpeechTranscript(
        result?['text'] as String? ?? '',
        mayBeIncomplete: result?['mayBeIncomplete'] as bool? ?? false,
      );
    } on PlatformException catch (error) {
      throw SpeechTranscriptionException(_errorOf(error.code), error.message);
    }
  }

  static SpeechTranscriptionError _errorOf(String code) => switch (code) {
    'permission_denied' => SpeechTranscriptionError.permissionDenied,
    'speech_unavailable' => SpeechTranscriptionError.speechUnavailable,
    'on_device_unsupported' => SpeechTranscriptionError.onDeviceUnsupported,
    'dictation_disabled' => SpeechTranscriptionError.dictationDisabled,
    'language_unsupported' => SpeechTranscriptionError.languageUnsupported,
    'unsupported_platform' => SpeechTranscriptionError.unsupportedPlatform,
    _ => SpeechTranscriptionError.failed,
  };
}
