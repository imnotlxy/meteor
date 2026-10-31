import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor_gstreamer/meteor_gstreamer.dart';
import 'package:path_provider/path_provider.dart';

/// What the platform could read of a video about to be sent: its displayed
/// size, its length and a still frame for the timeline.
class VideoMetadata {
  final int width;
  final int height;
  final Duration? duration;
  final VideoThumbnailFile? thumbnail;

  const VideoMetadata({
    required this.width,
    required this.height,
    this.duration,
    this.thumbnail,
  });
}

/// Reads a video's [VideoMetadata] the way [VideoMetadataReader.read] does;
/// tests substitute their own.
typedef VideoMetadataRead = Future<VideoMetadata?> Function(
  String path, {
  Future<void>? cancelled,
});

/// Reads [VideoMetadata] with each platform's own media framework:
/// GStreamer on Linux, MediaMetadataRetriever on Android,
/// AVAssetImageGenerator on Apple platforms and Media Foundation on Windows.
abstract final class VideoMetadataReader {
  static const MethodChannel _channel = MethodChannel('meteor/video_metadata');

  /// Null when the video cannot be read, which still lets it be sent, only
  /// without a size or still frame, and once [cancelled] completes, which
  /// is what ends the wait on a file the platform never finishes reading.
  /// The still frame is written to a temporary file the caller deletes once
  /// it is no longer shown or sent.
  static Future<VideoMetadata?> read(
    String path, {
    Future<void>? cancelled,
  }) async {
    final thumbnailPath = await _thumbnailPath();
    if (!kIsWeb && Platform.isLinux) {
      return _fromGstreamer(
        await MeteorGstreamer.probeVideo(
          path,
          thumbnailPath: thumbnailPath,
          cancelled: cancelled,
        ),
      );
    }
    return readWithChannel(
      path,
      thumbnailPath: thumbnailPath,
      cancelled: cancelled,
    );
  }

  /// Reads through the platform channel, which cannot stop a read already
  /// started. A read given up on keeps running, so its still frame is
  /// deleted only once the platform is done writing it; no caller ever sees
  /// that file.
  @visibleForTesting
  static Future<VideoMetadata?> readWithChannel(
    String path, {
    required String thumbnailPath,
    Future<void>? cancelled,
  }) async {
    final reading = _channel.invokeMapMethod<String, Object?>('readVideo', {
      'path': path,
      'thumbnailPath': thumbnailPath,
    });
    try {
      final answered = await Future.any<(Map<String, Object?>?,)?>([
        reading.then((result) => (result,)),
        if (cancelled != null) cancelled.then((_) => null),
      ]);
      if (answered == null) {
        unawaited(
          reading
              .then<void>((_) {}, onError: (_) {})
              .whenComplete(() => _deleteThumbnail(thumbnailPath)),
        );
        return null;
      }
      final metadata = switch (answered.$1) {
        final result? => _fromChannel(result, thumbnailPath),
        null => null,
      };
      if (metadata?.thumbnail == null) {
        await _deleteThumbnail(thumbnailPath);
      }
      return metadata;
    } on PlatformException {
      await _deleteThumbnail(thumbnailPath);
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static Future<void> _deleteThumbnail(String path) async {
    try {
      await File(path).delete();
    } on PathNotFoundException {
      // Nothing was written.
    }
  }

  static Future<String> _thumbnailPath() async {
    final directory = await getTemporaryDirectory();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    return '${directory.path}${Platform.pathSeparator}meteor-video-$stamp.jpg';
  }

  static VideoMetadata? _fromGstreamer(GstVideoProbe? probe) {
    if (probe == null) {
      return null;
    }
    return VideoMetadata(
      width: probe.width,
      height: probe.height,
      duration: probe.duration,
      thumbnail: probe.thumbnailWidth > 0 && probe.thumbnailHeight > 0
          ? VideoThumbnailFile(
              path: probe.thumbnailPath,
              mimeType: 'image/jpeg',
              width: probe.thumbnailWidth,
              height: probe.thumbnailHeight,
            )
          : null,
    );
  }

  static VideoMetadata? _fromChannel(
    Map<String, Object?> result,
    String thumbnailPath,
  ) {
    final width = result['width'];
    final height = result['height'];
    if (width is! int || height is! int) {
      return null;
    }
    final durationMs = result['durationMs'];
    final thumbnailWidth = result['thumbnailWidth'];
    final thumbnailHeight = result['thumbnailHeight'];
    return VideoMetadata(
      width: width,
      height: height,
      duration: durationMs is int && durationMs > 0
          ? Duration(milliseconds: durationMs)
          : null,
      thumbnail:
          thumbnailWidth is int &&
              thumbnailHeight is int &&
              thumbnailWidth > 0 &&
              thumbnailHeight > 0
          ? VideoThumbnailFile(
              path: thumbnailPath,
              mimeType: 'image/jpeg',
              width: thumbnailWidth,
              height: thumbnailHeight,
            )
          : null,
    );
  }
}
