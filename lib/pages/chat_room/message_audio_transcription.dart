part of 'chat_room_page.dart';

typedef _MessageAudioTranscriptionChangeListener = void Function();

typedef _MessageAudioTranscriptionGlobalChangeListener = void Function(
  String transcriptionKey,
);

enum _AudioTranscriptionStatus { idle, loading, success, error }

class _AudioTranscriptionSnapshot {
  final _AudioTranscriptionStatus status;
  final String? text;
  final String? message;

  const _AudioTranscriptionSnapshot._({
    required this.status,
    this.text,
    this.message,
  });

  static const idle = _AudioTranscriptionSnapshot._(
    status: _AudioTranscriptionStatus.idle,
  );

  const _AudioTranscriptionSnapshot.loading(String message)
    : this._(status: _AudioTranscriptionStatus.loading, message: message);

  const _AudioTranscriptionSnapshot.success(String text)
    : this._(status: _AudioTranscriptionStatus.success, text: text);

  const _AudioTranscriptionSnapshot.error(String message)
    : this._(status: _AudioTranscriptionStatus.error, message: message);
}

class _MessageAudioTranscriptionRepository {
  static const MethodChannel _channel = MethodChannel(
    'meteor/audio_transcription',
  );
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

  static bool get isSupported {
    if (kIsWeb) {
      return false;
    }
    return defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS;
  }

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
    _setSnapshot(
      key,
      const _AudioTranscriptionSnapshot.loading('Preparing audio…'),
    );

    try {
      final bytes = await _loadAudioBytes(
        key: key,
        roomId: roomId,
        audioSource: audioSource,
      );
      _setSnapshot(
        key,
        const _AudioTranscriptionSnapshot.loading(
          'Transcribing with Apple Speech…',
        ),
      );

      final text = await _channel.invokeMethod<String>('transcribeAudio', {
        'audioBytes': bytes,
        'mimeType': message.audioMimeType,
        'localeIdentifier': 'zh-CN',
      });
      final normalizedText = text?.trim() ?? '';
      if (normalizedText.isEmpty) {
        _setSnapshot(
          key,
          const _AudioTranscriptionSnapshot.error('No speech was detected.'),
        );
      } else {
        _setSnapshot(key, _AudioTranscriptionSnapshot.success(normalizedText));
      }
    } on PlatformException catch (error) {
      _setSnapshot(key, _AudioTranscriptionSnapshot.error(_messageFor(error)));
    } catch (_) {
      _setSnapshot(
        key,
        const _AudioTranscriptionSnapshot.error(
          'Could not transcribe this audio.',
        ),
      );
    } finally {
      _activeRequests.remove(key);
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
    required String audioSource,
  }) async {
    final repository = _MessageAudioRepository.instance;
    final cachedBytes = repository.cachedBytesFor(key);
    if (cachedBytes != null) {
      return cachedBytes;
    }

    final completer = Completer<Uint8List>();
    late final _MessageAudioSubscription subscription;
    subscription = repository.watch(key, () {
      final bytes = repository.cachedBytesFor(key);
      if (bytes != null && !completer.isCompleted) {
        completer.complete(bytes);
      } else if (repository.isUnavailable(key) && !completer.isCompleted) {
        completer.completeError(
          PlatformException(
            code: 'audio_unavailable',
            message: 'Audio could not be loaded.',
          ),
        );
      }
    });

    repository.request(roomId: roomId, audioSource: audioSource);
    try {
      return await completer.future.timeout(_audioLoadTimeout);
    } on TimeoutException {
      throw PlatformException(
        code: 'audio_timeout',
        message: 'Audio took too long to load.',
      );
    } finally {
      subscription.cancel();
    }
  }

  String _messageFor(PlatformException error) {
    switch (error.code) {
      case 'permission_denied':
        return 'Speech recognition permission was denied.';
      case 'speech_unavailable':
        return 'Speech recognition is not available right now.';
      case 'unsupported_platform':
        return 'Speech recognition is not supported on this device.';
      case 'audio_unavailable':
      case 'audio_timeout':
        return error.message ?? 'Audio could not be loaded.';
      default:
        return error.message ?? 'Could not transcribe this audio.';
    }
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
