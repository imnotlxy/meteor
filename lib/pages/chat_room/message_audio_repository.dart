// ignore_for_file: experimental_member_use

part of 'chat_room_page.dart';

typedef _MessageAudioChangeListener = void Function();

/// Local copies of audio messages, which Rust downloads, decrypts and keeps
/// in its media cache. Only their paths are held here; what plays one holds
/// a lease on it, which keeps the cache from evicting it meanwhile.
class _MessageAudioRepository {
  static const Duration retryDelay = Duration(seconds: 10);
  static const Duration pendingTimeout = Duration(seconds: 70);
  static const Duration preloadDurationLimit = Duration(minutes: 1);
  static final _MessageAudioRepository instance = _MessageAudioRepository._();

  final Map<String, String> _paths = <String, String>{};
  final Map<String, DateTime> _pendingAtByKey = <String, DateTime>{};
  final Map<String, DateTime> _failedAtByKey = <String, DateTime>{};
  final Map<String, Set<_MessageAudioChangeListener>> _listeners =
      <String, Set<_MessageAudioChangeListener>>{};

  _MessageAudioRepository._();

  void clear() {
    _paths.clear();
    _pendingAtByKey.clear();
    _failedAtByKey.clear();
  }

  String buildKey(String roomId, String audioSource) {
    return '$roomId|$audioSource';
  }

  String? cachedPathFor(String key) {
    return _paths[key];
  }

  /// Forgets a copy that could not be played, e.g. because the cache let
  /// it go, so the next request fetches it again.
  void forget(String key) {
    _paths.remove(key);
  }

  /// Asks Rust for the copy again right before it is played or read: that
  /// leases it to the caller, who releases it, and fetches it again if the
  /// cache let it go since.
  Future<MediaFileLease?> lease({
    required String roomId,
    required ChatMessage message,
  }) async {
    final audioSource = message.audioSource;
    if (audioSource == null) {
      return null;
    }
    final key = buildKey(roomId, audioSource);
    final session = AccountSession.current;
    MediaFileLease? lease;
    try {
      lease = await Hub.mediaFile(
        roomId: roomId,
        mediaSource: audioSource,
        fileName: message.audioFileName,
        mimeType: message.audioMimeType,
        declaredSize: message.audioSize,
      );
    } on HubException {
      lease = null;
    }
    if (!session.isCurrent) {
      lease?.release();
      return null;
    }
    if (lease == null) {
      _paths.remove(key);
    } else {
      _paths[key] = lease.path;
    }
    return lease;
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

    request(roomId: roomId, message: message);
  }

  Future<void> request({
    required String roomId,
    required ChatMessage message,
  }) async {
    final audioSource = message.audioSource;
    if (audioSource == null) {
      return;
    }
    final key = buildKey(roomId, audioSource);
    if (_paths.containsKey(key)) {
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

    String? path;
    try {
      final lease = await Hub.mediaFile(
        roomId: roomId,
        mediaSource: audioSource,
        fileName: message.audioFileName,
        mimeType: message.audioMimeType,
        declaredSize: message.audioSize,
      );
      // Only fetches the copy: playing it takes a lease of its own.
      lease.release();
      path = lease.path;
    } on HubException {
      path = null;
    }
    // A logout, the pending timeout or a newer request already resolved
    // this key.
    if (!session.isCurrent || _pendingAtByKey[key] != now) {
      return;
    }
    _pendingAtByKey.remove(key);

    if (path != null) {
      _paths[key] = path;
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

  /// Why the active file could not be played, when the player can tell.
  final PlaybackProblem? problem;

  const _AudioPlaybackSnapshot({
    required this.activeKey,
    required this.playing,
    required this.pending,
    required this.processingState,
    required this.position,
    required this.bufferedPosition,
    required this.duration,
    required this.error,
    this.problem,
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
  /// Replaced only by tests, which need a player of their own each.
  static _MessageAudioPlaybackController instance =
      _MessageAudioPlaybackController._();

  final AudioPlayer _player = AudioPlayer();

  /// Replaceable so widget tests need no real player to explain a failure.
  PlaybackProblemResolver resolveProblem = PlaybackProblem.forFile;
  final ValueNotifier<_AudioPlaybackSnapshot> snapshot =
      ValueNotifier<_AudioPlaybackSnapshot>(_AudioPlaybackSnapshot.idle);

  String? _activeKey;
  String? _pendingRequestedKey;

  /// Keeps the cache from evicting the file the player has.
  MediaFileLease? _lease;
  bool _playing = false;
  ProcessingState _processingState = ProcessingState.idle;
  Duration _position = Duration.zero;
  Duration _bufferedPosition = Duration.zero;
  Duration? _duration;
  String? _error;
  PlaybackProblem? _problem;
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
    _problem = null;
    _stopPlayer();
    _publish();
  }

  /// Releases the file's lease once the player let go of it.
  void _stopPlayer() {
    final lease = _lease;
    _lease = null;
    unawaited(_player.stop().whenComplete(() => lease?.release()));
  }

  bool shouldAutoplay(String key) {
    return _pendingRequestedKey == key && _activeKey == key;
  }

  /// Plays [path], or the copy [leaseFile] leases instead when given, which
  /// is released once the player let go of it; null from it means the file
  /// is no longer available.
  Future<void> playFile({
    required String key,
    required String path,
    required Duration? fallbackDuration,
    Future<MediaFileLease?> Function()? leaseFile,
    VoidCallback? onFailed,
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
    _problem = null;
    _publish();

    final previous = _lease;
    _lease = null;
    try {
      await _player.stop();
      previous?.release();
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }

      final String playable;
      if (leaseFile == null) {
        playable = path;
      } else {
        final lease = await leaseFile();
        if (requestRevision != _requestRevision || _activeKey != key) {
          lease?.release();
          return;
        }
        if (lease == null) {
          onFailed?.call();
          markLoadFailed(key);
          return;
        }
        _lease = lease;
        playable = lease.path;
      }

      await _player.setFilePath(playable, preload: true);
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }

      _duration = _player.duration ?? fallbackDuration;
      await _player.play();
    } catch (_) {
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }
      onFailed?.call();
      _lease?.release();
      _lease = null;
      _playing = false;
      _processingState = ProcessingState.idle;
      _error = 'Failed to play audio';
      _problem = resolveProblem(path);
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
    _stopPlayer();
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
    _problem = null;
    _stopPlayer();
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
      problem: _error == null ? null : _problem,
    );
  }
}
