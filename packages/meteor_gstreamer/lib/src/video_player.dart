import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'backend.dart';
import 'events.dart';

/// `video_player` on Linux: each controller is a Rust `playbin` that draws
/// into a Flutter texture.
class GstVideoPlayer extends VideoPlayerPlatform {
  GstVideoPlayer([GstBackend? backend]) : _backend = backend;

  final GstBackend? _backend;
  GstBackend get _gst => _backend ?? GstBackend.instance;
  final Map<int, int?> _textureIds = {};

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) => createWithOptions(
    VideoCreationOptions(
      dataSource: dataSource,
      viewType: VideoViewType.textureView,
    ),
  );

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final uri = _uriOf(options.dataSource);
    final player = _gst.open(uri, video: true);
    if (player == null) {
      throw PlatformException(
        code: const GstUnavailable().code,
        message: 'GStreamer is not available',
      );
    }
    _textureIds[player.id] = player.textureId;
    return player.id;
  }

  static String _uriOf(DataSource source) {
    switch (source.sourceType) {
      case DataSourceType.asset:
        final asset = source.package == null
            ? source.asset!
            : 'packages/${source.package}/${source.asset}';
        final bundle = File(Platform.resolvedExecutable).parent.path;
        return Uri.file('$bundle/data/flutter_assets/$asset').toString();
      case DataSourceType.file:
      case DataSourceType.network:
      case DataSourceType.contentUri:
        return source.uri!;
    }
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    return _gst
        .events(playerId)
        .transform(
          StreamTransformer.fromHandlers(
            handleData: (event, sink) {
              switch (event) {
                case GstInitialized(:final duration, :final size):
                  sink.add(
                    VideoEvent(
                      eventType: VideoEventType.initialized,
                      duration: duration ?? Duration.zero,
                      size: size,
                    ),
                  );
                  // Files are local, so all of one is there from the start.
                  sink.add(
                    VideoEvent(
                      eventType: VideoEventType.bufferingUpdate,
                      buffered: [
                        DurationRange(Duration.zero, duration ?? Duration.zero),
                      ],
                    ),
                  );
                case GstPlayingChanged(:final playing):
                  sink.add(
                    VideoEvent(
                      eventType: VideoEventType.isPlayingStateUpdate,
                      isPlaying: playing,
                    ),
                  );
                case GstCompleted():
                  sink.add(VideoEvent(eventType: VideoEventType.completed));
                case GstFailed(:final failure):
                  sink.addError(
                    PlatformException(
                      code: failure.code,
                      message: 'GStreamer could not play the video',
                    ),
                  );
                case GstDurationChanged() || GstSeekDone():
                  break;
              }
            },
          ),
        );
  }

  @override
  Future<void> dispose(int playerId) async {
    _textureIds.remove(playerId);
    _gst.dispose(playerId);
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async =>
      _gst.bindings?.setLooping(playerId, looping);

  @override
  Future<void> play(int playerId) async => _gst.bindings?.play(playerId);

  @override
  Future<void> pause(int playerId) async => _gst.bindings?.pause(playerId);

  @override
  Future<void> setVolume(int playerId, double volume) async =>
      _gst.bindings?.setVolume(playerId, volume);

  @override
  Future<void> seekTo(int playerId, Duration position) async =>
      _gst.bindings?.seek(playerId, position.inMilliseconds);

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async =>
      _gst.bindings?.setRate(playerId, speed);

  @override
  Future<Duration> getPosition(int playerId) async =>
      Duration(milliseconds: _gst.bindings?.position(playerId) ?? 0);

  @override
  Widget buildView(int playerId) {
    final textureId = _textureIds[playerId];
    return textureId == null
        ? const SizedBox.shrink()
        : Texture(textureId: textureId);
  }

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> setAllowBackgroundPlayback(bool allowBackgroundPlayback) async {}
}
