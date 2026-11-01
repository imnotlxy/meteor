part of 'chat_room_page.dart';

typedef _MessageAudioTranscriptionChangeListener = void Function();

typedef _MessageAudioTranscriptionGlobalChangeListener = void Function(
  String transcriptionKey,
);

enum _AudioTranscriptionStatus { idle, loading, success, error }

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
  unsupported;

  String message(AppLocalizations l10n) => switch (this) {
    preparing => l10n.transcriptionPreparing,
    transcribing => l10n.transcriptionInProgress,
    noSpeech => l10n.transcriptionNoSpeech,
    failed => l10n.transcriptionFailed,
    audioUnavailable => l10n.transcriptionAudioUnavailable,
    audioTimeout => l10n.transcriptionAudioTimeout,
    permissionDenied => l10n.transcriptionPermissionDenied,
    speechUnavailable => l10n.transcriptionSpeechUnavailable,
    unsupported => l10n.transcriptionUnsupported,
  };
}

class _AudioTranscriptionSnapshot {
  final _AudioTranscriptionStatus status;
  final String? text;
  final _AudioTranscriptionNotice? notice;

  /// The platform's own error message, preferred over a generic [notice].
  final String? errorDetail;

  const _AudioTranscriptionSnapshot._({
    required this.status,
    this.text,
    this.notice,
    this.errorDetail,
  });

  static const idle = _AudioTranscriptionSnapshot._(
    status: _AudioTranscriptionStatus.idle,
  );

  const _AudioTranscriptionSnapshot.loading(_AudioTranscriptionNotice notice)
    : this._(status: _AudioTranscriptionStatus.loading, notice: notice);

  const _AudioTranscriptionSnapshot.success(String text)
    : this._(status: _AudioTranscriptionStatus.success, text: text);

  const _AudioTranscriptionSnapshot.error(
    _AudioTranscriptionNotice notice, {
    String? detail,
  }) : this._(
         status: _AudioTranscriptionStatus.error,
         notice: notice,
         errorDetail: detail,
       );

  String? message(AppLocalizations l10n) =>
      errorDetail ?? notice?.message(l10n);
}

/// The voice message could not be read for transcribing.
class _AudioLoadFailure implements Exception {
  final _AudioTranscriptionNotice notice;

  const _AudioLoadFailure(this.notice);

  const _AudioLoadFailure.unavailable()
    : this(_AudioTranscriptionNotice.audioUnavailable);
}

class _MessageAudioTranscriptionRepository {
  static const Duration _audioLoadTimeout = Duration(seconds: 75);
  static final _MessageAudioTranscriptionRepository instance =
      _MessageAudioTranscriptionRepository._();

  final Map<String, _AudioTranscriptionSnapshot> _snapshots =
      <String, _AudioTranscriptionSnapshot>{};
  final Map<String, Set<_MessageAudioTranscriptionChangeListener>> _listeners =
      <String, Set<_MessageAudioTranscriptionChangeListener>>{};
  final Set<_MessageAudioTranscriptionGlobalChangeListener> _globalListeners =
      <_MessageAudioTranscriptionGlobalChangeListener>{};
  final Set<String> _activeRequests = <String>{};

  _MessageAudioTranscriptionRepository._();

  void clear() {
    _snapshots.clear();
    _activeRequests.clear();
  }

  static bool get isSupported => MeteorSpeech.isSupported;

  _AudioTranscriptionSnapshot snapshotFor(String key) {
    return _snapshots[key] ?? _AudioTranscriptionSnapshot.idle;
  }

  void addGlobalListener(
    _MessageAudioTranscriptionGlobalChangeListener listener,
  ) {
    _globalListeners.add(listener);
  }

  void removeGlobalListener(
    _MessageAudioTranscriptionGlobalChangeListener listener,
  ) {
    _globalListeners.remove(listener);
  }

  _MessageAudioSubscription watch(
    String key,
    _MessageAudioTranscriptionChangeListener listener,
  ) {
    (_listeners[key] ??= <_MessageAudioTranscriptionChangeListener>{}).add(
      listener,
    );
    return _MessageAudioSubscription(() {
      final listeners = _listeners[key];
      if (listeners == null) {
        return;
      }
      listeners.remove(listener);
      if (listeners.isEmpty) {
        _listeners.remove(key);
      }
    });
  }

  Future<void> transcribe({
    required String roomId,
    required ChatMessage message,
  }) async {
    if (!isSupported || _activeRequests.contains(_keyFor(roomId, message))) {
      return;
    }

    final audioSource = message.audioSource;
    if (audioSource == null) {
      return;
    }

    final key = _MessageAudioRepository.instance.buildKey(roomId, audioSource);
    final existing = snapshotFor(key);
    if (existing.status == _AudioTranscriptionStatus.success) {
      return;
    }

    _activeRequests.add(key);
    final session = AccountSession.current;
    void updateIfCurrent(_AudioTranscriptionSnapshot snapshot) {
      if (session.isCurrent) {
        _setSnapshot(key, snapshot);
      }
    }

    _setSnapshot(
      key,
      const _AudioTranscriptionSnapshot.loading(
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
        const _AudioTranscriptionSnapshot.loading(
          _AudioTranscriptionNotice.transcribing,
        ),
      );

      final text = await MeteorSpeech.transcribe(
        bytes,
        mimeType: message.audioMimeType,
        localeIdentifier: 'zh-CN',
      );
      final normalizedText = text.trim();
      if (normalizedText.isEmpty) {
        updateIfCurrent(
          const _AudioTranscriptionSnapshot.error(
            _AudioTranscriptionNotice.noSpeech,
          ),
        );
      } else {
        updateIfCurrent(_AudioTranscriptionSnapshot.success(normalizedText));
      }
    } on SpeechTranscriptionException catch (error) {
      updateIfCurrent(_errorSnapshotFor(error));
    } on _AudioLoadFailure catch (failure) {
      updateIfCurrent(_AudioTranscriptionSnapshot.error(failure.notice));
    } catch (_) {
      updateIfCurrent(
        const _AudioTranscriptionSnapshot.error(
          _AudioTranscriptionNotice.failed,
        ),
      );
    } finally {
      if (session.isCurrent) {
        _activeRequests.remove(key);
      }
    }
  }

  String _keyFor(String roomId, ChatMessage message) {
    final audioSource = message.audioSource;
    return audioSource == null
        ? '$roomId|${message.id}'
        : _MessageAudioRepository.instance.buildKey(roomId, audioSource);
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
      _MessageAudioRepository.instance.forget(key);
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
    final repository = _MessageAudioRepository.instance;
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
    final repository = _MessageAudioRepository.instance;

    final completer = Completer<void>();
    late final _MessageAudioSubscription subscription;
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

  _AudioTranscriptionSnapshot _errorSnapshotFor(
    SpeechTranscriptionException error,
  ) {
    return switch (error.error) {
      SpeechTranscriptionError.permissionDenied =>
        const _AudioTranscriptionSnapshot.error(
          _AudioTranscriptionNotice.permissionDenied,
        ),
      SpeechTranscriptionError.speechUnavailable =>
        const _AudioTranscriptionSnapshot.error(
          _AudioTranscriptionNotice.speechUnavailable,
        ),
      SpeechTranscriptionError.unsupportedPlatform =>
        const _AudioTranscriptionSnapshot.error(
          _AudioTranscriptionNotice.unsupported,
        ),
      SpeechTranscriptionError.failed => _AudioTranscriptionSnapshot.error(
        _AudioTranscriptionNotice.failed,
        detail: error.message,
      ),
    };
  }

  void _setSnapshot(String key, _AudioTranscriptionSnapshot snapshot) {
    _snapshots[key] = snapshot;
    _notify(key);
  }

  void _notify(String key) {
    final listeners = _listeners[key];
    if (listeners != null && listeners.isNotEmpty) {
      for (final listener in List<_MessageAudioTranscriptionChangeListener>.of(
        listeners,
      )) {
        listener();
      }
    }

    if (_globalListeners.isEmpty) {
      return;
    }

    for (final listener
        in List<_MessageAudioTranscriptionGlobalChangeListener>.of(
          _globalListeners,
        )) {
      listener(key);
    }
  }
}
