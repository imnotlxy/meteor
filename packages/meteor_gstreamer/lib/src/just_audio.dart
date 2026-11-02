import 'dart:async';

import 'package:flutter/services.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

import 'backend.dart';
import 'events.dart';

/// `just_audio` on Linux, one audio-only `playbin` per loaded source.
/// Playlists are not needed by the app: the first URI source is played.
class GstJustAudio extends JustAudioPlatform {
  GstJustAudio([GstBackend? backend]) : _backend = backend;

  final GstBackend? _backend;
  final Map<String, GstAudioPlayer> _players = {};

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final player = GstAudioPlayer(request.id, _backend ?? GstBackend.instance);
    _players[request.id] = player;
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async {
    await _players.remove(request.id)?.dispose(DisposeRequest());
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) async {
    final players = [..._players.values];
    _players.clear();
    for (final player in players) {
      await player.dispose(DisposeRequest());
    }
    return DisposeAllPlayersResponse();
  }
}

class GstAudioPlayer extends AudioPlayerPlatform {
  GstAudioPlayer(super.id, this._gst);

  final GstBackend _gst;
  final StreamController<PlaybackEventMessage> _playbackEvents =
      StreamController.broadcast();
  final StreamController<PlayerDataMessage> _playerData =
      StreamController.broadcast();

  int? _player;
  StreamSubscription<GstPlayerEvent>? _subscription;
  ProcessingStateMessage _processingState = ProcessingStateMessage.idle;
  Duration _position = Duration.zero;
  DateTime _positionTime = DateTime.now();
  Duration? _duration;
  bool _playing = false;
  double _speed = 1;
  Completer<LoadResponse>? _loading;
  Completer<void>? _playUntilStopped;

  /// Every seek waiting for the player, which answers each seek it is sent
  /// and fails, ends or is released otherwise; any of those ends the wait.
  Completer<void>? _seeking;

  /// The player failed and stopped, so it no longer answers seeks.
  bool _failed = false;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      _playbackEvents.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream => _playerData.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _release();
    final source = _firstUriSource(request.audioSourceMessage);
    if (source == null) {
      throw PlatformException(
        code: const GstUnsupportedFile().code,
        message: 'Only URI sources can be played',
      );
    }
    _duration = null;
    _playing = false;
    _failed = false;
    _setPosition(request.initialPosition ?? Duration.zero);
    _processingState = ProcessingStateMessage.loading;
    _broadcast();

    final player = _gst.open(source.uri, video: false);
    if (player == null) {
      _processingState = ProcessingStateMessage.idle;
      _broadcast();
      throw PlatformException(
        code: const GstUnavailable().code,
        message: 'GStreamer is not available',
      );
    }
    final id = player.id;
    _player = id;
    final loading = _loading = Completer<LoadResponse>();
    _subscription = _gst.events(id).listen(_handleEvent, onDone: _endSeeks);
    if (_speed != 1) {
      _gst.bindings?.setRate(id, _speed);
    }
    final initialPosition = request.initialPosition;
    if (initialPosition != null && initialPosition > Duration.zero) {
      _gst.bindings?.seek(id, initialPosition.inMilliseconds);
    }
    return loading.future;
  }

  static UriAudioSourceMessage? _firstUriSource(AudioSourceMessage message) =>
      switch (message) {
        UriAudioSourceMessage() => message,
        ConcatenatingAudioSourceMessage(:final children) =>
          children.map(_firstUriSource).nonNulls.firstOrNull,
        _ => null,
      };

  void _handleEvent(GstPlayerEvent event) {
    switch (event) {
      case GstInitialized(:final duration):
        _duration = duration;
        _processingState = ProcessingStateMessage.ready;
        _broadcast();
        _loading?.complete(LoadResponse(duration: duration));
        _loading = null;
      case GstDurationChanged(:final duration):
        _duration = duration;
        _broadcast();
      case GstPlayingChanged(:final playing, :final position):
        _setPosition(position);
        if (!playing) {
          _playing = false;
        }
        _broadcast();
      case GstSeekDone(:final position):
        _setPosition(position);
        _endSeeks();
        _broadcast();
      case GstCompleted(:final position):
        _setPosition(position);
        _playing = false;
        _processingState = ProcessingStateMessage.completed;
        _endPlay();
        _broadcast();
        _publishData(PlayerDataMessage(playing: false));
      case GstFailed(:final failure):
        _playing = false;
        _failed = true;
        _processingState = ProcessingStateMessage.idle;
        _endPlay();
        _endSeeks();
        final error = PlatformException(
          code: failure.code,
          message: 'GStreamer could not play the audio',
        );
        final loading = _loading;
        _loading = null;
        if (loading != null) {
          loading.completeError(error);
        } else {
          _playbackEvents.addError(error);
        }
        _broadcast();
    }
  }

  void _setPosition(Duration position) {
    _position = position;
    _positionTime = DateTime.now();
  }

  /// Where playback is now, as just_audio extrapolates it between events.
  Duration get _currentPosition {
    if (!_playing || _processingState != ProcessingStateMessage.ready) {
      return _position;
    }
    final elapsed = DateTime.now().difference(_positionTime) * _speed;
    final position = _position + elapsed;
    final duration = _duration;
    return duration != null && position > duration ? duration : position;
  }

  void _broadcast() {
    if (_playbackEvents.isClosed) {
      return;
    }
    _playbackEvents.add(
      PlaybackEventMessage(
        processingState: _processingState,
        updateTime: _positionTime,
        updatePosition: _position,
        // Sources are local files, all of which is there from the start.
        bufferedPosition: _duration ?? Duration.zero,
        duration: _duration,
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
  }

  /// just_audio may still forward settings to a player it has disposed.
  void _publishData(PlayerDataMessage message) {
    if (!_playerData.isClosed) {
      _playerData.add(message);
    }
  }

  /// Completes when playback pauses, ends or the source is replaced, as
  /// just_audio expects of `play`.
  @override
  Future<PlayResponse> play(PlayRequest request) async {
    final id = _player;
    if (id == null) {
      return PlayResponse();
    }
    if (_processingState == ProcessingStateMessage.completed) {
      _setPosition(Duration.zero);
      _processingState = ProcessingStateMessage.ready;
    }
    _playing = true;
    _gst.bindings?.play(id);
    _broadcast();
    final until = _playUntilStopped ??= Completer<void>();
    await until.future;
    return PlayResponse();
  }

  void _endPlay() {
    _playUntilStopped?.complete();
    _playUntilStopped = null;
  }

  void _endSeeks() {
    _seeking?.complete();
    _seeking = null;
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    final id = _player;
    _setPosition(_currentPosition);
    _playing = false;
    if (id != null) {
      _gst.bindings?.pause(id);
    }
    _endPlay();
    _broadcast();
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    final id = _player;
    final position = request.position ?? Duration.zero;
    _setPosition(position);
    if (_processingState == ProcessingStateMessage.completed) {
      _processingState = ProcessingStateMessage.ready;
    }
    _broadcast();
    final bindings = _gst.bindings;
    if (id != null && bindings != null && !_failed) {
      final seeking = _seeking ??= Completer<void>();
      bindings.seek(id, position.inMilliseconds);
      await seeking.future;
    }
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async {
    final id = _player;
    if (id != null) {
      _gst.bindings?.setVolume(id, request.volume);
    }
    _publishData(PlayerDataMessage(volume: request.volume));
    return SetVolumeResponse();
  }

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    _setPosition(_currentPosition);
    _speed = request.speed;
    final id = _player;
    if (id != null) {
      _gst.bindings?.setRate(id, request.speed);
    }
    _publishData(PlayerDataMessage(speed: request.speed));
    return SetSpeedResponse();
  }

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async {
    final id = _player;
    if (id != null) {
      _gst.bindings?.setLooping(id, request.loopMode != LoopModeMessage.off);
    }
    return SetLoopModeResponse();
  }

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async => SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest request,
  ) async => SetShuffleOrderResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    _release();
    _processingState = ProcessingStateMessage.idle;
    await _playbackEvents.close();
    await _playerData.close();
    return DisposeResponse();
  }

  void _release() {
    final id = _player;
    _player = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    if (id != null) {
      _gst.dispose(id);
    }
    _endPlay();
    _endSeeks();
    final loading = _loading;
    _loading = null;
    loading?.completeError(
      PlatformException(code: 'abort', message: 'Loading interrupted'),
    );
  }
}
