import 'dart:async';

import 'package:flutter/services.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';

/// Stands in for the platform's audio players: remembers what they load and
/// reports playback only when a test tells it to.
class FakeAudioPlatform extends JustAudioPlatform {
  final players = <FakeAudioPlayer>[];
  final unplayable = <String>{};
  final _loadWaiters = <(bool Function(String uri), Completer<void>)>[];

  /// Completes once a player has loaded a source whose URI [matches] accepts.
  /// just_audio gets there on real time, which the fake clock does not wait
  /// for, so await it in `tester.runAsync`.
  Future<void> loadOf(bool Function(String uri) matches) {
    final loadedUris = players.map((player) => player.loadedUri).nonNulls;
    if (loadedUris.any(matches)) {
      return Future.value();
    }
    final loaded = Completer<void>();
    _loadWaiters.add((matches, loaded));
    return loaded.future;
  }

  void _loaded(String uri) {
    _loadWaiters.removeWhere((waiter) {
      final (matches, loaded) = waiter;
      if (!matches(uri)) {
        return false;
      }
      loaded.complete();
      return true;
    });
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final player = FakeAudioPlayer(request.id, this);
    players.add(player);
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) async => DisposeAllPlayersResponse();
}

class FakeAudioPlayer extends AudioPlayerPlatform {
  static const length = Duration(seconds: 4);

  final FakeAudioPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  String? loadedUri;
  Duration position = Duration.zero;

  FakeAudioPlayer(super.id, this.platform);

  void _emit(ProcessingStateMessage state) {
    _events.add(
      PlaybackEventMessage(
        processingState: state,
        updateTime: DateTime.now(),
        updatePosition: position,
        bufferedPosition: length,
        duration: length,
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
  }

  /// Reports [elapsed] more of playback, as the platform does while playing.
  void advance(Duration elapsed) {
    position += elapsed;
    _emit(ProcessingStateMessage.ready);
  }

  void finish() {
    position = length;
    _emit(ProcessingStateMessage.completed);
  }

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final message = request.audioSourceMessage;
    final source =
        (message is ConcatenatingAudioSourceMessage
                ? message.children.single
                : message)
            as UriAudioSourceMessage;
    loadedUri = source.uri;
    platform._loaded(source.uri);
    if (platform.unplayable.contains(Uri.parse(source.uri).path)) {
      throw PlatformException(code: 'abort', message: 'cannot play');
    }
    position = Duration.zero;
    _emit(ProcessingStateMessage.ready);
    return LoadResponse(duration: length);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    position = request.position ?? Duration.zero;
    _emit(ProcessingStateMessage.ready);
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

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
    await _events.close();
    return DisposeResponse();
  }
}
