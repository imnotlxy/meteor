// ignore_for_file: experimental_member_use

part of 'chat_room_page.dart';

typedef _MessageAudioChangeListener = void Function();

class _MessageAudioRepository {
  static const Duration retryDelay = Duration(seconds: 10);
  static const Duration pendingTimeout = Duration(seconds: 70);
  static const Duration preloadDurationLimit = Duration(minutes: 1);
  static const int maxCachedBytes = 16 * 1024 * 1024;
  static final _MessageAudioRepository instance = _MessageAudioRepository._();

  late final ByteBudgetCache<Uint8List> _cache = ByteBudgetCache<Uint8List>(
    maxBytes: maxCachedBytes,
    sizeOf: (bytes) => bytes.lengthInBytes,
    isRetained: _listeners.containsKey,
  );
  final Map<String, DateTime> _pendingAtByKey = <String, DateTime>{};
  final Map<String, DateTime> _failedAtByKey = <String, DateTime>{};
  final Map<String, Set<_MessageAudioChangeListener>> _listeners =
      <String, Set<_MessageAudioChangeListener>>{};

  _MessageAudioRepository._();

  void clear() {
    _cache.clear();
    _pendingAtByKey.clear();
    _failedAtByKey.clear();
  }

  String buildKey(String roomId, String audioSource) {
    return '$roomId|$audioSource';
  }

  Uint8List? cachedBytesFor(String key) {
    return _cache.get(key);
  }

  bool isPending(String key) {
    final pendingAt = _pendingAtByKey[key];
    if (pendingAt == null) {
      return false;
    }
    return DateTime.now().difference(pendingAt) < pendingTimeout;
  }

  bool isUnavailable(String key) {
    return _failedAtByKey.containsKey(key);
  }

  _MessageAudioSubscription watch(
    String key,
    _MessageAudioChangeListener listener,
  ) {
    (_listeners[key] ??= <_MessageAudioChangeListener>{}).add(listener);
    return _MessageAudioSubscription(() {
      final listeners = _listeners[key];
      if (listeners == null) {
        return;
      }
      listeners.remove(listener);
      if (listeners.isEmpty) {
        _listeners.remove(key);
        _cache.trim();
      }
    });
  }

  void preload({required String roomId, required ChatMessage message}) {
    final audioSource = message.audioSource;
    final duration = message.audioDuration;
    if (audioSource == null ||
        duration == null ||
        duration > preloadDurationLimit) {
      return;
    }

    request(roomId: roomId, audioSource: audioSource);
  }

  Future<void> request({
    required String roomId,
    required String audioSource,
  }) async {
    final key = buildKey(roomId, audioSource);
    if (_cache.containsKey(key)) {
      return;
    }

    final now = DateTime.now();
    final pendingAt = _pendingAtByKey[key];
    if (pendingAt != null && now.difference(pendingAt) < pendingTimeout) {
      return;
    }
    if (pendingAt != null) {
      _pendingAtByKey.remove(key);
    }

    final failedAt = _failedAtByKey[key];
    if (failedAt != null && now.difference(failedAt) < retryDelay) {
      return;
    }

    _failedAtByKey.remove(key);
    _pendingAtByKey[key] = now;
    _schedulePendingTimeout(key, now);
    _notify(key);
    final session = AccountSession.current;

    Uint8List? bytes;
    try {
      bytes = await Hub.messageAudio(roomId: roomId, audioSource: audioSource);
    } on HubException {
      bytes = null;
    }
    // A logout, the pending timeout or a newer request already resolved
    // this key.
    if (!session.isCurrent || _pendingAtByKey[key] != now) {
      return;
    }
    _pendingAtByKey.remove(key);

    if (bytes != null && bytes.isNotEmpty) {
      _cache.put(key, bytes);
      _failedAtByKey.remove(key);
    } else {
      _failedAtByKey[key] = DateTime.now();
    }

    _notify(key);
  }

  void _schedulePendingTimeout(String key, DateTime pendingAt) {
    Future<void>.delayed(pendingTimeout, () {
      if (_pendingAtByKey[key] != pendingAt) {
        return;
      }

      _pendingAtByKey.remove(key);
      _failedAtByKey[key] = DateTime.now();
      _notify(key);
    });
  }

  void _notify(String key) {
    final listeners = _listeners[key];
    if (listeners == null || listeners.isEmpty) {
      return;
    }

    for (final listener in List<_MessageAudioChangeListener>.of(listeners)) {
      listener();
    }
  }
}

class _MessageAudioSubscription {
  final VoidCallback _cancel;

  _MessageAudioSubscription(this._cancel);

  void cancel() {
    _cancel();
  }
}

class _AudioPlaybackSnapshot {
  final String? activeKey;
  final bool playing;
  final bool pending;
  final ProcessingState processingState;
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;
  final String? error;

  const _AudioPlaybackSnapshot({
    required this.activeKey,
    required this.playing,
    required this.pending,
    required this.processingState,
    required this.position,
    required this.bufferedPosition,
    required this.duration,
    required this.error,
  });

  static const idle = _AudioPlaybackSnapshot(
    activeKey: null,
    playing: false,
    pending: false,
    processingState: ProcessingState.idle,
    position: Duration.zero,
    bufferedPosition: Duration.zero,
    duration: null,
    error: null,
  );

  bool get isLoading =>
      pending ||
      processingState == ProcessingState.loading ||
      processingState == ProcessingState.buffering;
}

class _MessageAudioPlaybackController {
  static final _MessageAudioPlaybackController instance =
      _MessageAudioPlaybackController._();

  final AudioPlayer _player = AudioPlayer();
  final ValueNotifier<_AudioPlaybackSnapshot> snapshot =
      ValueNotifier<_AudioPlaybackSnapshot>(_AudioPlaybackSnapshot.idle);

  String? _activeKey;
  String? _pendingRequestedKey;
  bool _playing = false;
  ProcessingState _processingState = ProcessingState.idle;
  Duration _position = Duration.zero;
  Duration _bufferedPosition = Duration.zero;
  Duration? _duration;
  String? _error;
  int _requestRevision = 0;

  _MessageAudioPlaybackController._() {
    _player.playerStateStream.listen((playerState) {
      _playing = playerState.playing;
      _processingState = playerState.processingState;
      if (playerState.processingState == ProcessingState.completed) {
        _playing = false;
        _position = Duration.zero;
        unawaited(_player.pause());
        unawaited(_player.seek(Duration.zero));
      }
      _publish();
    });
    _player.positionStream.listen((position) {
      _position = position;
      _publish();
    });
    _player.bufferedPositionStream.listen((position) {
      _bufferedPosition = position;
      _publish();
    });
    _player.durationStream.listen((duration) {
      _duration = duration ?? _duration;
      _publish();
    });
  }

  void requestPlaybackWhenReady(String key) {
    _requestRevision++;
    _pendingRequestedKey = key;
    _activeKey = key;
    _playing = false;
    _processingState = ProcessingState.loading;
    _position = Duration.zero;
    _bufferedPosition = Duration.zero;
    _duration = null;
    _error = null;
    unawaited(_player.stop());
    _publish();
  }

  bool shouldAutoplay(String key) {
    return _pendingRequestedKey == key && _activeKey == key;
  }

  Future<void> playBytes({
    required String key,
    required Uint8List bytes,
    required String? mimeType,
    required Duration? fallbackDuration,
  }) async {
    if (_activeKey == key &&
        _pendingRequestedKey == null &&
        _processingState != ProcessingState.idle) {
      await _toggleCurrentPlayback();
      return;
    }

    final requestRevision = ++_requestRevision;
    _pendingRequestedKey = null;
    _activeKey = key;
    _playing = false;
    _processingState = ProcessingState.loading;
    _position = Duration.zero;
    _bufferedPosition = Duration.zero;
    _duration = fallbackDuration;
    _error = null;
    _publish();

    try {
      await _player.stop();
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }

      await _player.setAudioSource(
        _MemoryAudioSource(bytes, contentType: mimeType ?? 'audio/mpeg'),
        preload: true,
      );
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }

      _duration = _player.duration ?? fallbackDuration;
      await _player.play();
    } catch (_) {
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }
      _playing = false;
      _processingState = ProcessingState.idle;
      _error = 'Failed to play audio';
      _publish();
    }
  }

  Future<void> playFile({
    required String key,
    required String path,
    required Duration? fallbackDuration,
  }) async {
    if (_activeKey == key && _processingState != ProcessingState.idle) {
      await _toggleCurrentPlayback();
      return;
    }

    final requestRevision = ++_requestRevision;
    _pendingRequestedKey = null;
    _activeKey = key;
    _playing = false;
    _processingState = ProcessingState.loading;
    _position = Duration.zero;
    _bufferedPosition = Duration.zero;
    _duration = fallbackDuration;
    _error = null;
    _publish();

    try {
      await _player.stop();
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }

      await _player.setFilePath(path, preload: true);
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }

      _duration = _player.duration ?? fallbackDuration;
      await _player.play();
    } catch (_) {
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }
      _playing = false;
      _processingState = ProcessingState.idle;
      _error = 'Failed to play audio';
      _publish();
    }
  }

  Future<void> _toggleCurrentPlayback() async {
    if (_playing) {
      await _player.pause();
      return;
    }

    if (_processingState == ProcessingState.completed) {
      _position = Duration.zero;
      _publish();
      await _player.seek(Duration.zero);
    }
    await _player.play();
  }

  void seek(String key, Duration position) {
    if (_activeKey != key) {
      return;
    }
    unawaited(_player.seek(position));
  }

  void markLoadFailed(String key) {
    if (_activeKey != key) {
      return;
    }
    _requestRevision++;
    _pendingRequestedKey = null;
    _playing = false;
    _processingState = ProcessingState.idle;
    _error = 'Failed to load audio';
    unawaited(_player.stop());
    _publish();
  }

  void stopForRoom(String roomId) {
    final key = _activeKey;
    if (key == null || !key.startsWith('$roomId|')) {
      return;
    }
    stop();
  }

  void stop() {
    _requestRevision++;
    _activeKey = null;
    _pendingRequestedKey = null;
    _playing = false;
    _processingState = ProcessingState.idle;
    _position = Duration.zero;
    _bufferedPosition = Duration.zero;
    _duration = null;
    _error = null;
    unawaited(_player.stop());
    _publish();
  }

  void _publish() {
    snapshot.value = _AudioPlaybackSnapshot(
      activeKey: _activeKey,
      playing: _playing,
      pending: _pendingRequestedKey != null,
      processingState: _processingState,
      position: _position,
      bufferedPosition: _bufferedPosition,
      duration: _duration,
      error: _error,
    );
  }
}

class _MemoryAudioSource extends StreamAudioSource {
  final Uint8List bytes;
  final String contentType;

  _MemoryAudioSource(this.bytes, {required this.contentType});

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final resolvedStart = (start ?? 0).clamp(0, bytes.length).toInt();
    final resolvedEnd = (end ?? bytes.length)
        .clamp(resolvedStart, bytes.length)
        .toInt();
    final resolvedLength = resolvedEnd - resolvedStart;

    return StreamAudioResponse(
      sourceLength: bytes.length,
      contentLength: resolvedLength,
      offset: resolvedStart,
      stream: Stream<Uint8List>.value(
        Uint8List.sublistView(bytes, resolvedStart, resolvedEnd),
      ),
      contentType: contentType,
    );
  }
}
