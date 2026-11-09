part of 'message_audio.dart';

enum AudioTranscriptionStatus { idle, loading, success, error }

/// What a loading or failed transcription tells the user; resolved to text
/// only when shown, so it follows the current UI language.
enum _AudioTranscriptionNotice {
  preparing,
  transcribing,
  noSpeech,
  failed,
  audioUnavailable,
  audioTimeout,
  permissionDenied,
  speechUnavailable,
  onDeviceUnsupported,
  dictationDisabled,
  languageUnsupported,
  unsupported;

  /// Allowing Apple's servers in settings gets past this one.
  bool get offersSettings =>
      this == onDeviceUnsupported || this == dictationDisabled;

  String message(AppLocalizations l10n) => switch (this) {
    preparing => l10n.transcriptionPreparing,
    transcribing => l10n.transcriptionInProgress,
    noSpeech => l10n.transcriptionNoSpeech,
    failed => l10n.transcriptionFailed,
    audioUnavailable => l10n.transcriptionAudioUnavailable,
    audioTimeout => l10n.transcriptionAudioTimeout,
    permissionDenied => l10n.transcriptionPermissionDenied,
    speechUnavailable => l10n.transcriptionSpeechUnavailable,
    onDeviceUnsupported => l10n.transcriptionOnDeviceUnsupported,
    dictationDisabled => l10n.transcriptionDictationDisabled,
    languageUnsupported => l10n.transcriptionLanguageUnsupported,
    unsupported => l10n.transcriptionUnsupported,
  };
}

class AudioTranscriptionSnapshot {
  final AudioTranscriptionStatus status;
  final String? text;
  final _AudioTranscriptionNotice? _notice;

  /// The platform's own error message, preferred over a generic [_notice].
  final String? errorDetail;

  final bool mayBeIncomplete;

  const AudioTranscriptionSnapshot._({
    required this.status,
    this.text,
    this._notice,
    this.errorDetail,
    this.mayBeIncomplete = false,
  });

  static const idle = AudioTranscriptionSnapshot._(
    status: AudioTranscriptionStatus.idle,
  );

  const AudioTranscriptionSnapshot._loading(_AudioTranscriptionNotice notice)
    : this._(status: AudioTranscriptionStatus.loading, notice: notice);

  const AudioTranscriptionSnapshot.success(
    String text, {
    bool mayBeIncomplete = false,
  }) : this._(
         status: AudioTranscriptionStatus.success,
         text: text,
         mayBeIncomplete: mayBeIncomplete,
       );

  const AudioTranscriptionSnapshot._error(
    _AudioTranscriptionNotice notice, {
    String? detail,
  }) : this._(
         status: AudioTranscriptionStatus.error,
         notice: notice,
         errorDetail: detail,
       );

  String? message(AppLocalizations l10n) =>
      errorDetail ?? _notice?.message(l10n);

  bool get offersSettings =>
      status == AudioTranscriptionStatus.error &&
      (_notice?.offersSettings ?? false);
}

/// The voice message could not be read for transcribing.
class _AudioLoadFailure implements Exception {
  final _AudioTranscriptionNotice notice;

  const _AudioLoadFailure(this.notice);

  const _AudioLoadFailure.unavailable()
    : this(_AudioTranscriptionNotice.audioUnavailable);
}

class MessageAudioTranscriptionRepository {
  static const Duration _audioLoadTimeout = Duration(seconds: 75);
  static final MessageAudioTranscriptionRepository instance =
      MessageAudioTranscriptionRepository._();

  final Map<String, AudioTranscriptionSnapshot> _snapshots =
      <String, AudioTranscriptionSnapshot>{};
  final KeyedListeners _listeners = KeyedListeners();
  final Set<String> _activeRequests = <String>{};

  MessageAudioTranscriptionRepository._();

  void clear() {
    _snapshots.clear();
    _activeRequests.clear();
  }

  static bool get isSupported => MeteorSpeech.isSupported;

  AudioTranscriptionSnapshot snapshotFor(String key) {
    return _snapshots[key] ?? AudioTranscriptionSnapshot.idle;
  }

  /// Hears of every transcription change, told whose.
  KeyedSubscription watchEveryKey(void Function(String key) listener) =>
      _listeners.watchEveryKey(listener);

  KeyedSubscription watch(String key, VoidCallback listener) =>
      _listeners.watch(key, listener);

  /// Without [settings], the audio stays on the device and the system
  /// language is recognized.
  Future<void> transcribe({
    required String roomId,
    required ChatMessage message,
    AppSettingsController? settings,
  }) async {
    if (!isSupported || _activeRequests.contains(_keyFor(roomId, message))) {
      return;
    }

    final audioSource = message.audio?.source;
    if (audioSource == null) {
      return;
    }

    final key = MessageAudioRepository.instance.buildKey(roomId, audioSource);
    final existing = snapshotFor(key);
    if (existing.status == AudioTranscriptionStatus.success) {
      return;
    }

    _activeRequests.add(key);
    final session = AccountSession.current;
    void updateIfCurrent(AudioTranscriptionSnapshot snapshot) {
      if (session.isCurrent) {
        _setSnapshot(key, snapshot);
      }
    }

    _setSnapshot(
      key,
      const AudioTranscriptionSnapshot._loading(
        _AudioTranscriptionNotice.preparing,
      ),
    );

    try {
      final bytes = await _loadAudioBytes(
        key: key,
        roomId: roomId,
        message: message,
      );
      updateIfCurrent(
        const AudioTranscriptionSnapshot._loading(
          _AudioTranscriptionNotice.transcribing,
        ),
      );

      final transcript = await MeteorSpeech.transcribe(
        bytes,
        mimeType: message.audio?.mimeType,
        duration: message.audio?.duration,
        localeIdentifier: _recognitionLocale(settings).toLanguageTag(),
        allowServer: settings?.allowAppleSpeechServers ?? false,
      );
      final normalizedText = transcript.text.trim();
      if (normalizedText.isEmpty) {
        updateIfCurrent(
          const AudioTranscriptionSnapshot._error(
            _AudioTranscriptionNotice.noSpeech,
          ),
        );
      } else {
        updateIfCurrent(
          AudioTranscriptionSnapshot.success(
            normalizedText,
            mayBeIncomplete: transcript.mayBeIncomplete,
          ),
        );
      }
    } on SpeechTranscriptionException catch (error) {
      updateIfCurrent(_errorSnapshotFor(error));
    } on _AudioLoadFailure catch (failure) {
      updateIfCurrent(AudioTranscriptionSnapshot._error(failure.notice));
    } catch (_) {
      updateIfCurrent(
        const AudioTranscriptionSnapshot._error(
          _AudioTranscriptionNotice.failed,
        ),
      );
    } finally {
      if (session.isCurrent) {
        _activeRequests.remove(key);
      }
    }
  }

  /// The raw system language rather than the resolved UI locale: speech in a
  /// language the app is not translated into is still recognizable.
  Locale _recognitionLocale(AppSettingsController? settings) =>
      settings?.language.locale ??
      WidgetsBinding.instance.platformDispatcher.locale;

  String _keyFor(String roomId, ChatMessage message) {
    final audioSource = message.audio?.source;
    return audioSource == null
        ? '$roomId|${message.id}'
        : MessageAudioRepository.instance.buildKey(roomId, audioSource);
  }

  Future<Uint8List> _loadAudioBytes({
    required String key,
    required String roomId,
    required ChatMessage message,
  }) async {
    final lease = await _leaseAudio(key: key, roomId: roomId, message: message);
    try {
      return await File(lease.path).readAsBytes();
    } on FileSystemException {
      MessageAudioRepository.instance.forget(key);
      throw const _AudioLoadFailure.unavailable();
    } finally {
      lease.release();
    }
  }

  Future<MediaFileLease> _leaseAudio({
    required String key,
    required String roomId,
    required ChatMessage message,
  }) async {
    final repository = MessageAudioRepository.instance;
    if (repository.cachedPathFor(key) != null) {
      final lease = await repository.lease(roomId: roomId, message: message);
      if (lease != null) {
        return lease;
      }
    }
    await _waitUntilFetched(key: key, roomId: roomId, message: message);
    final lease = await repository.lease(roomId: roomId, message: message);
    if (lease == null) {
      throw const _AudioLoadFailure.unavailable();
    }
    return lease;
  }

  Future<void> _waitUntilFetched({
    required String key,
    required String roomId,
    required ChatMessage message,
  }) async {
    final repository = MessageAudioRepository.instance;

    final completer = Completer<void>();
    late final KeyedSubscription subscription;
    subscription = repository.watch(key, () {
      final path = repository.cachedPathFor(key);
      if (path != null && !completer.isCompleted) {
        completer.complete();
      } else if (repository.isUnavailable(key) && !completer.isCompleted) {
        completer.completeError(const _AudioLoadFailure.unavailable());
      }
    });

    repository.request(roomId: roomId, message: message);
    try {
      return await completer.future.timeout(_audioLoadTimeout);
    } on TimeoutException {
      throw const _AudioLoadFailure(_AudioTranscriptionNotice.audioTimeout);
    } finally {
      subscription.cancel();
    }
  }

  AudioTranscriptionSnapshot _errorSnapshotFor(
    SpeechTranscriptionException error,
  ) {
    return switch (error.error) {
      SpeechTranscriptionError.permissionDenied =>
        const AudioTranscriptionSnapshot._error(
          _AudioTranscriptionNotice.permissionDenied,
        ),
      SpeechTranscriptionError.speechUnavailable =>
        const AudioTranscriptionSnapshot._error(
          _AudioTranscriptionNotice.speechUnavailable,
        ),
      SpeechTranscriptionError.onDeviceUnsupported =>
        const AudioTranscriptionSnapshot._error(
          _AudioTranscriptionNotice.onDeviceUnsupported,
        ),
      SpeechTranscriptionError.dictationDisabled =>
        const AudioTranscriptionSnapshot._error(
          _AudioTranscriptionNotice.dictationDisabled,
        ),
      SpeechTranscriptionError.languageUnsupported =>
        const AudioTranscriptionSnapshot._error(
          _AudioTranscriptionNotice.languageUnsupported,
        ),
      SpeechTranscriptionError.unsupportedPlatform =>
        const AudioTranscriptionSnapshot._error(
          _AudioTranscriptionNotice.unsupported,
        ),
      SpeechTranscriptionError.failed => AudioTranscriptionSnapshot._error(
        _AudioTranscriptionNotice.failed,
        detail: error.message,
      ),
    };
  }

  void _setSnapshot(String key, AudioTranscriptionSnapshot snapshot) {
    _snapshots[key] = snapshot;
    _listeners.notify(key);
  }
}

@visibleForTesting
Future<void> transcribeAudioForTesting({
  required String roomId,
  required ChatMessage message,
  AppSettingsController? settings,
}) => MessageAudioTranscriptionRepository.instance.transcribe(
  roomId: roomId,
  message: message,
  settings: settings,
);

@visibleForTesting
void clearAudioTranscriptionsForTesting() =>
    MessageAudioTranscriptionRepository.instance.clear();
