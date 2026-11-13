/// Transcribes voice messages with the system speech recognizer, which only
/// iOS and macOS offer.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor_plugin_support/meteor_plugin_support.dart';

/// Why the system could not transcribe a recording.
enum SpeechTranscriptionError {
  permissionDenied,

  /// No recognizer for the language, or it cannot be used right now.
  speechUnavailable,

  /// This device cannot recognize the language on its own, and recordings
  /// are never sent to Apple's servers.
  onDeviceUnsupported,

  /// On-device recognition is switched off along with system Dictation.
  dictationDisabled,

  /// The system has no recognizer for the language at all.
  languageUnsupported,

  /// The recording is no longer where it was said to be, or cannot be read.
  audioUnavailable,

  /// Anything else; [SpeechTranscriptionException.message] says what.
  failed,
}

/// Its message is the recognizer's own explanation, in the system language.
typedef SpeechTranscriptionException =
    PlatformCallException<SpeechTranscriptionError>;

class MeteorSpeech {
  MeteorSpeech._();

  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/audio_transcription',
  );

  static bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  /// Recognizes what is spoken in the file at [audioPath], on this device
  /// only, in the language of the BCP 47 [localeIdentifier], or the system's
  /// when omitted. Empty when nothing was recognized. The recognizer reads the
  /// file itself, so a recording of any size never passes through Dart; it
  /// must stay in place until this completes. Throws
  /// [SpeechTranscriptionException] when the recognizer fails.
  static Future<String> transcribe(
    String audioPath, {
    String? mimeType,
    String? localeIdentifier,
  }) async {
    final result = await withPlatformErrors(
      () => _channel.invokeMapMethod<String, Object?>('transcribeAudio', {
        'audioPath': audioPath,
        'mimeType': mimeType,
        'localeIdentifier': localeIdentifier,
      }),
      _errorOf,
    );
    return result?['text'] as String? ?? '';
  }

  static SpeechTranscriptionError _errorOf(String code) => switch (code) {
    'permission_denied' => SpeechTranscriptionError.permissionDenied,
    'speech_unavailable' => SpeechTranscriptionError.speechUnavailable,
    'on_device_unsupported' => SpeechTranscriptionError.onDeviceUnsupported,
    'dictation_disabled' => SpeechTranscriptionError.dictationDisabled,
    'language_unsupported' => SpeechTranscriptionError.languageUnsupported,
    'audio_unavailable' => SpeechTranscriptionError.audioUnavailable,
    _ => SpeechTranscriptionError.failed,
  };
}
