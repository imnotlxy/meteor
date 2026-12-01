// ignore_for_file: experimental_member_use

part of 'message_audio.dart';

/// Local copies of audio messages, which Rust downloads, decrypts and keeps
/// in its media cache. Only their paths are held here; what plays one holds
/// a lease on it, which keeps the cache from evicting it meanwhile.
///
/// One for the app like the player it feeds, which plays on whatever page
/// shows, and emptied by [clear] when the session ends.
class MessageAudioRepository {
  static const Duration retryDelay = Duration(seconds: 10);
  static const Duration pendingTimeout = Duration(seconds: 70);
  static const Duration preloadDurationLimit = Duration(minutes: 1);

  /// The most a preload fetches, whatever duration and size the sender
  /// declared: a minute at 256 kbit/s, well above what voice messages use.
  static const int preloadSizeLimit = 2 * 1024 * 1024;
  static final MessageAudioRepository instance = MessageAudioRepository._();

  final Map<String, String> _paths = <String, String>{};
  final Map<String, DateTime> _pendingAtByKey = <String, DateTime>{};
  final Map<String, DateTime> _failedAtByKey = <String, DateTime>{};

  /// Preloaded once each: a file that turned out too large would otherwise
  /// be fetched up to the limit again whenever it scrolls into view.
  final Set<String> _preloadedKeys = <String>{};

  /// The pending requests nobody asked for, which one that was asked for
  /// does not wait behind.
  final Set<String> _preloadingKeys = <String>{};
  final KeyedListeners _listeners = KeyedListeners();

  /// Bumped by [clear], so that a file asked for before it is not kept for
  /// the session after it.
  int _clears = 0;

  MessageAudioRepository._();

  void clear() {
    _clears++;
    _paths.clear();
    _pendingAtByKey.clear();
    _failedAtByKey.clear();
    _preloadedKeys.clear();
    _preloadingKeys.clear();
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
    final audioSource = message.audio?.source;
    if (audioSource == null) {
      return null;
    }
    final key = buildKey(roomId, audioSource);
    final clears = _clears;
    MediaFileLease? lease;
    try {
      lease = await Hub.mediaFile(
        roomId: roomId,
        mediaSource: audioSource,
        fileName: message.audio?.fileName,
        mimeType: message.audio?.mimeType,
        declaredSize: message.audio?.size,
      );
    } on HubException {
      lease = null;
    }
    if (clears != _clears) {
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

  KeyedSubscription watch(String key, VoidCallback listener) =>
      _listeners.watch(key, listener);

  void preload({required String roomId, required ChatMessage message}) {
    final audioSource = message.audio?.source;
    final duration = message.audio?.duration;
    final size = message.audio?.size;
    if (audioSource == null ||
        duration == null ||
        duration > preloadDurationLimit ||
        (size != null && size > preloadSizeLimit)) {
      return;
    }
    if (!_preloadedKeys.add(buildKey(roomId, audioSource))) {
      return;
    }

    _fetch(roomId: roomId, message: message, maxBytes: preloadSizeLimit);
  }

  Future<void> request({
    required String roomId,
    required ChatMessage message,
  }) => _fetch(roomId: roomId, message: message);

  /// With [maxBytes] it is a preload, whose failure is nothing to show: the
  /// file is fetched again, without a limit, once it is asked for.
  Future<void> _fetch({
    required String roomId,
    required ChatMessage message,
    int? maxBytes,
  }) async {
    final isPreload = maxBytes != null;
    final audioSource = message.audio?.source;
    if (audioSource == null) {
      return;
    }
    final key = buildKey(roomId, audioSource);
    if (_paths.containsKey(key)) {
      return;
    }

    final now = DateTime.now();
    final pendingAt = _pendingAtByKey[key];
    final isOvertakingPreload = !isPreload && _preloadingKeys.contains(key);
    if (pendingAt != null &&
        now.difference(pendingAt) < pendingTimeout &&
        !isOvertakingPreload) {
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
    if (isPreload) {
      _preloadingKeys.add(key);
    } else {
      _preloadingKeys.remove(key);
    }
    _schedulePendingTimeout(key, now);
    _listeners.notify(key);
    final clears = _clears;

    String? path;
    try {
      final lease = await Hub.mediaFile(
        roomId: roomId,
        mediaSource: audioSource,
        fileName: message.audio?.fileName,
        mimeType: message.audio?.mimeType,
        declaredSize: message.audio?.size,
        maxBytes: maxBytes,
      );
      // Only fetches the copy: playing it takes a lease of its own.
      lease.release();
      path = lease.path;
    } on HubException {
      path = null;
    }
    // A logout, the pending timeout or a newer request already resolved
    // this key.
    if (clears != _clears || _pendingAtByKey[key] != now) {
      return;
    }
    _pendingAtByKey.remove(key);
    _preloadingKeys.remove(key);

    if (path != null) {
      _paths[key] = path;
      _failedAtByKey.remove(key);
    } else if (!isPreload) {
      _failedAtByKey[key] = DateTime.now();
    }

    _listeners.notify(key);
  }

  void _schedulePendingTimeout(String key, DateTime pendingAt) {
    Future<void>.delayed(pendingTimeout, () {
      if (_pendingAtByKey[key] != pendingAt) {
        return;
      }

      _pendingAtByKey.remove(key);
      if (!_preloadingKeys.remove(key)) {
        _failedAtByKey[key] = DateTime.now();
      }
      _listeners.notify(key);
    });
  }
}

/// The message a voice playback belongs to, and where it was played, as the
/// player bar shows it outside its chat.
class VoiceTrack {
  final String key;
  final String roomId;
  final String? threadRootEventId;
  final String roomName;
  final ChatMessage message;

  const VoiceTrack({
    required this.key,
    required this.roomId,
    required this.threadRootEventId,
    required this.roomName,
    required this.message,
  });
}

/// The messages a voice message played among, which the next unheard one is
/// picked from.
abstract interface class _VoiceQueue {
  String get roomId;
  String? get threadRootEventId;
  String get roomName;

  /// Oldest first, as the timeline holds them.
  List<ChatMessage> get messages;
}

/// A chat page's loaded timeline, offered for as long as the page is open.
class VoiceQueueSource implements _VoiceQueue {
  @override
  final String roomId;
  @override
  final String? threadRootEventId;
  final String Function() _readRoomName;
  final List<ChatMessage> Function() _readMessages;
  final ChatTimelineSource Function() _readTimeline;

  VoiceQueueSource({
    required this.roomId,
    required this.threadRootEventId,
    required this._readRoomName,
    required this._readMessages,
    required this._readTimeline,
  });

  @override
  String get roomName => _readRoomName();

  @override
  List<ChatMessage> get messages => _readMessages();

  /// The timeline [messages] come from, which a page closing hands over to
  /// the queue it leaves behind.
  ChatTimelineSource get timeline => _readTimeline();

  bool _isSameChatAs(_VoiceQueue queue) =>
      roomId == queue.roomId && threadRootEventId == queue.threadRootEventId;
}

/// What is left of a closed chat page: its timeline, kept open so playback
/// goes on to the next voice message without the page and sees what happened
/// since it closed, such as a retracted message. Without one, the message
/// playing has nothing to go on to. It must be [release]d.
class _DetachedVoiceQueue implements _VoiceQueue {
  @override
  final String roomId;
  @override
  final String? threadRootEventId;
  @override
  final String roomName;
  final ChatTimelineSource? _timeline;

  _DetachedVoiceQueue.of(VoiceQueueSource source, {required bool keepsTimeline})
    : roomId = source.roomId,
      threadRootEventId = source.threadRootEventId,
      roomName = source.roomName,
      _timeline = keepsTimeline ? source.timeline : null;

  /// Empty once the timeline is gone, e.g. as the user left the room.
  @override
  List<ChatMessage> get messages => _timeline?.readMessages() ?? const [];

  void release() => _timeline?.dispose();
}

class AudioPlaybackSnapshot {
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

  /// The message playing, unless it is a recording not sent yet.
  final VoiceTrack? track;

  /// Set once the active file played to its end with nothing to follow it.
  final bool ended;

  const AudioPlaybackSnapshot({
    required this.activeKey,
    required this.playing,
    required this.pending,
    required this.processingState,
    required this.position,
    required this.bufferedPosition,
    required this.duration,
    required this.error,
    this.problem,
    this.track,
    this.ended = false,
  });

  static const idle = AudioPlaybackSnapshot(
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

class MessageAudioPlaybackController {
  /// Replaced only by tests, which need a player of their own each.
  static MessageAudioPlaybackController instance =
      MessageAudioPlaybackController._();

  /// The user's playback preferences; unset in tests, which get the
  /// defaults.
  static AppSettingsController? settings;

  final AudioPlayer _player = AudioPlayer();

  /// Replaceable so widget tests need no real player to explain a failure.
  PlaybackProblemResolver resolveProblem = PlaybackProblem.forFile;
  final ValueNotifier<AudioPlaybackSnapshot> snapshot =
      ValueNotifier<AudioPlaybackSnapshot>(AudioPlaybackSnapshot.idle);

  String? _activeKey;
  String? _pendingRequestedKey;

  /// Plays the requested message once its file arrives, even if the bubble
  /// that asked for it is gone by then.
  KeyedSubscription? _pendingFileSubscription;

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

  /// The request whose end was handled, as the player reports completion
  /// more than once.
  int? _completedRevision;

  /// The request whose file the player has: stopping the previous file for
  /// a new request reports that file's completion once more.
  int? _loadedRevision;
  bool _ended = false;
  VoiceTrack? _track;
  _VoiceQueue? _queue;
  final List<VoiceQueueSource> _queueSources = [];

  /// Voice messages started in this session. Matrix keeps no listened
  /// state, so playing in sequence only skips the ones heard here.
  final Set<String> _listenedKeys = {};

  MessageAudioPlaybackController._() {
    _player.playerStateStream.listen((playerState) {
      _playing = playerState.playing;
      _processingState = playerState.processingState;
      if (playerState.processingState == ProcessingState.completed) {
        _playing = false;
        _position = Duration.zero;
        _handleCompleted();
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

  static bool get _playsInSequence =>
      settings?.playVoiceMessagesInSequence ?? true;

  static bool get _keepsPlayingOutsideRoom =>
      settings?.keepVoicePlayingOutsideRoom ?? true;

  static double get _speed => settings?.voicePlaybackSpeed.rate ?? 1;

  bool isListened(String key) => _listenedKeys.contains(key);

  /// Offers [source]'s messages to play on from while its page is open.
  void attachQueue(VoiceQueueSource source) {
    _queueSources.add(source);
  }

  /// Called as [source]'s messages change. Playback that went on without
  /// its page returns to a reopened one only once that holds the playing
  /// message: until then only the old queue knows what comes next.
  void handleQueueChanged(VoiceQueueSource source) {
    final queue = _queue;
    if (queue is _DetachedVoiceQueue &&
        source._isSameChatAs(queue) &&
        _holdsTrack(source)) {
      _replaceQueue(source);
    }
  }

  bool _holdsTrack(_VoiceQueue queue) {
    final track = _track;
    return track != null && _indexIn(queue.messages, track.message) >= 0;
  }

  /// Called as [source]'s page closes: what plays from it goes on with its
  /// timeline, or stops if the user does not want that or it is over.
  /// Returns whether the timeline shown was taken over, which the page then
  /// must not dispose.
  bool detachQueue(VoiceQueueSource source) {
    _queueSources.remove(source);
    final track = _track;
    final isOwnPlayback =
        identical(_queue, source) ||
        (_queue == null && track != null && track.roomId == source.roomId);
    if (!isOwnPlayback) {
      return false;
    }
    if (!_keepsPlayingOutsideRoom || _ended || _error != null) {
      // Pages detach while being unmounted, when the player bars elsewhere
      // may not rebuild yet.
      final revision = _requestRevision;
      scheduleMicrotask(() {
        if (_requestRevision == revision) {
          stop();
        }
      });
      return false;
    }
    if (!identical(_queue, source)) {
      _queue = _DetachedVoiceQueue.of(source, keepsTimeline: false);
      return false;
    }
    for (final other in _queueSources.reversed) {
      if (other._isSameChatAs(source) && _holdsTrack(other)) {
        _queue = other;
        return false;
      }
    }
    _queue = _DetachedVoiceQueue.of(source, keepsTimeline: true);
    return true;
  }

  void _replaceQueue(_VoiceQueue? queue) {
    final previous = _queue;
    _queue = queue;
    if (previous is _DetachedVoiceQueue && !identical(previous, queue)) {
      previous.release();
    }
  }

  /// Follows a change of the user's playback preferences.
  void applySettings() {
    _applySpeed();
    if (!_keepsPlayingOutsideRoom && _queue is _DetachedVoiceQueue) {
      stop();
    }
  }

  void _applySpeed() {
    final speed = _speed;
    if (_player.speed != speed) {
      unawaited(_player.setSpeed(speed));
    }
  }

  void requestPlaybackWhenReady(
    String key, {
    String? roomId,
    ChatMessage? message,
  }) {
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
    _ended = false;
    _setTrack(key, roomId, message);
    _stopPlayer();
    _pendingFileSubscription?.cancel();
    _pendingFileSubscription = roomId == null || message == null
        ? null
        : MessageAudioRepository.instance.watch(
            key,
            () => _handlePendingFileChanged(key, roomId, message),
          );
    _publish();
  }

  void _handlePendingFileChanged(
    String key,
    String roomId,
    ChatMessage message,
  ) {
    final repository = MessageAudioRepository.instance;
    if (_pendingRequestedKey != key || _activeKey != key) {
      _cancelPendingFile();
      return;
    }
    if (repository.cachedPathFor(key) != null) {
      _cancelPendingFile();
      unawaited(playMessage(roomId: roomId, message: message));
    } else if (repository.isUnavailable(key)) {
      _cancelPendingFile();
      markLoadFailed(key);
    }
  }

  void _cancelPendingFile() {
    _pendingFileSubscription?.cancel();
    _pendingFileSubscription = null;
  }

  /// Releases the file's lease once the player let go of it.
  void _stopPlayer() {
    final lease = _lease;
    _lease = null;
    unawaited(_player.stop().whenComplete(() => lease?.release()));
  }

  void _setTrack(String key, String? roomId, ChatMessage? message) {
    if (roomId == null || message == null) {
      _track = null;
      _replaceQueue(null);
      return;
    }
    final queue = _queueFor(roomId, message);
    _replaceQueue(queue);
    _track = VoiceTrack(
      key: key,
      roomId: roomId,
      threadRootEventId: queue?.threadRootEventId,
      roomName: queue?.roomName ?? roomId,
      message: message,
    );
  }

  /// The open page that shows [message], or the one that played the message
  /// before it when playing on after that page closed.
  _VoiceQueue? _queueFor(String roomId, ChatMessage message) {
    for (final source in _queueSources.reversed) {
      if (source.roomId == roomId && _indexIn(source.messages, message) >= 0) {
        return source;
      }
    }
    final queue = _queue;
    if (queue != null &&
        queue.roomId == roomId &&
        _indexIn(queue.messages, message) >= 0) {
      return queue;
    }
    return null;
  }

  static int _indexIn(List<ChatMessage> messages, ChatMessage message) {
    final eventId = message.eventId;
    return messages.lastIndexWhere(
      (candidate) =>
          candidate.id == message.id ||
          (eventId != null && candidate.eventId == eventId),
    );
  }

  /// Plays a voice or audio message, fetching its file first if needed.
  Future<void> playMessage({
    required String roomId,
    required ChatMessage message,
  }) {
    final audioSource = message.audio?.source;
    if (audioSource == null) {
      return Future.value();
    }
    final repository = MessageAudioRepository.instance;
    final key = repository.buildKey(roomId, audioSource);
    return playFile(
      key: key,
      path: repository.cachedPathFor(key),
      fallbackDuration: message.audio?.duration,
      leaseFile: () => repository.lease(roomId: roomId, message: message),
      onFailed: () => repository.forget(key),
      roomId: roomId,
      message: message,
    );
  }

  /// Plays [path], or the copy [leaseFile] leases instead when given, which
  /// is released once the player let go of it; null from it means the file
  /// is no longer available. [roomId] and [message] tell which message it
  /// is, for playing on to the next one and for the player bar.
  Future<void> playFile({
    required String key,
    required String? path,
    required Duration? fallbackDuration,
    Future<MediaFileLease?> Function()? leaseFile,
    VoidCallback? onFailed,
    String? roomId,
    ChatMessage? message,
  }) async {
    if (_activeKey == key &&
        _pendingRequestedKey == null &&
        _processingState != ProcessingState.idle) {
      await _toggleCurrentPlayback();
      return;
    }

    final requestRevision = ++_requestRevision;
    _cancelPendingFile();
    _pendingRequestedKey = null;
    _activeKey = key;
    _playing = false;
    _processingState = ProcessingState.loading;
    _position = Duration.zero;
    _bufferedPosition = Duration.zero;
    _duration = fallbackDuration;
    _error = null;
    _problem = null;
    _ended = false;
    _setTrack(key, roomId, message);
    _publish();

    final previous = _lease;
    _lease = null;
    String? playable = path;
    try {
      await _player.stop();
      previous?.release();
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }

      if (leaseFile != null) {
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
      if (playable == null) {
        markLoadFailed(key);
        return;
      }

      await _player.setFilePath(playable, preload: true);
      if (requestRevision != _requestRevision || _activeKey != key) {
        return;
      }

      _loadedRevision = requestRevision;
      _duration = _player.duration ?? fallbackDuration;
      if (_track != null) {
        _listenedKeys.add(key);
        _preloadNext();
      }
      _applySpeed();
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
      _problem = playable == null ? null : resolveProblem(playable);
      _publish();
      _stopIfDetached();
    }
  }

  /// Nothing shows a failure outside its chat, which leaves nothing to keep
  /// the queue for.
  void _stopIfDetached() {
    if (_queue is _DetachedVoiceQueue) {
      stop();
    }
  }

  /// The voice message after the playing one in its chat that the user has
  /// not listened to yet, if the user wants voice messages played in a row.
  ChatMessage? _nextUnlistened() {
    final track = _track;
    final queue = _queue;
    if (!_playsInSequence ||
        track == null ||
        queue == null ||
        !track.message.isVoiceMessage) {
      return null;
    }
    final messages = queue.messages;
    final index = _indexIn(messages, track.message);
    if (index < 0) {
      return null;
    }
    final repository = MessageAudioRepository.instance;
    for (final message in messages.skip(index + 1)) {
      final audioSource = message.audio?.source;
      if (audioSource == null ||
          !message.isVoiceMessage ||
          message.isMe ||
          message.isDeleted) {
        continue;
      }
      if (!isListened(repository.buildKey(track.roomId, audioSource))) {
        return message;
      }
    }
    return null;
  }

  /// Fetches the next voice message while this one plays, so it starts
  /// without a pause.
  void _preloadNext() {
    final track = _track;
    final next = _nextUnlistened();
    if (track != null && next != null) {
      MessageAudioRepository.instance.preload(
        roomId: track.roomId,
        message: next,
      );
    }
  }

  void _handleCompleted() {
    if (_completedRevision == _requestRevision ||
        _loadedRevision != _requestRevision) {
      return;
    }
    _completedRevision = _requestRevision;
    final track = _track;
    final next = _nextUnlistened();
    if (track != null && next != null) {
      unawaited(playMessage(roomId: track.roomId, message: next));
      return;
    }
    // Only a bubble could play it again, and its page is gone: nothing may
    // keep holding the file and the timeline for that.
    if (_queue is _DetachedVoiceQueue) {
      stop();
      return;
    }
    _ended = true;
    unawaited(_player.pause());
    unawaited(_player.seek(Duration.zero));
  }

  Future<void> _toggleCurrentPlayback() async {
    if (_playing) {
      await _player.pause();
      return;
    }

    _ended = false;
    _completedRevision = null;
    if (_processingState == ProcessingState.completed) {
      _position = Duration.zero;
      _publish();
      await _player.seek(Duration.zero);
    }
    _applySpeed();
    await _player.play();
  }

  /// Pauses or resumes what is playing, e.g. from the player bar.
  Future<void> togglePlayback() async {
    if (_activeKey == null || _pendingRequestedKey != null) {
      return;
    }
    await _toggleCurrentPlayback();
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
    _cancelPendingFile();
    _pendingRequestedKey = null;
    _playing = false;
    _processingState = ProcessingState.idle;
    _error = 'Failed to load audio';
    _stopPlayer();
    _publish();
    _stopIfDetached();
  }

  void stop() {
    _requestRevision++;
    _cancelPendingFile();
    _activeKey = null;
    _pendingRequestedKey = null;
    _playing = false;
    _processingState = ProcessingState.idle;
    _position = Duration.zero;
    _bufferedPosition = Duration.zero;
    _duration = null;
    _error = null;
    _problem = null;
    _ended = false;
    _track = null;
    _replaceQueue(null);
    _stopPlayer();
    _publish();
  }

  /// Stops playing and forgets what was listened to, as the account that
  /// played it signs out or is switched away from.
  void forgetSession() {
    stop();
    _listenedKeys.clear();
  }

  void _publish() {
    snapshot.value = AudioPlaybackSnapshot(
      activeKey: _activeKey,
      playing: _playing,
      pending: _pendingRequestedKey != null,
      processingState: _processingState,
      position: _position,
      bufferedPosition: _bufferedPosition,
      duration: _duration,
      error: _error,
      problem: _error == null ? null : _problem,
      track: _track,
      ended: _ended,
    );
  }
}
