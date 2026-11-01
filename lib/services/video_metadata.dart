import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor_gstreamer/meteor_gstreamer.dart';
import 'package:meteor_media/meteor_media.dart';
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
    return _fromSystem(
      await SystemVideoReader.read(
        path,
        thumbnailPath: thumbnailPath,
        cancelled: cancelled,
      ),
    );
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

  static VideoMetadata? _fromSystem(SystemVideoInfo? info) {
    if (info == null) {
      return null;
    }
    return VideoMetadata(
      width: info.width,
      height: info.height,
      duration: info.duration,
      thumbnail: switch (info.thumbnail) {
        (:final path, :final width, :final height) => VideoThumbnailFile(
          path: path,
          mimeType: 'image/jpeg',
          width: width,
          height: height,
        ),
        null => null,
      },
    );
  }
}
