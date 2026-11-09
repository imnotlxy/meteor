import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// What the platform read of a video: its displayed size, its length and,
/// when a still frame could be decoded, the JPEG it was written to.
class SystemVideoInfo {
  final int width;
  final int height;
  final Duration? duration;
  final ({String path, int width, int height})? thumbnail;

  const SystemVideoInfo({
    required this.width,
    required this.height,
    this.duration,
    this.thumbnail,
  });
}

/// Reads [SystemVideoInfo] with MediaMetadataRetriever on Android,
/// AVAssetImageGenerator on iOS and macOS and Media Foundation on Windows.
/// Other platforms have no implementation.
abstract final class SystemVideoReader {
  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/video_metadata',
  );

  /// Null when the video cannot be read or the platform has no reader, and
  /// once [cancelled] completes, which is what ends the wait on a file the
  /// platform never finishes reading. The still frame is written to
  /// [thumbnailPath], which the caller deletes once it is no longer shown or
  /// sent; it is deleted here whenever no still frame is handed back.
  ///
  /// The platform cannot stop a read already started. A read given up on
  /// keeps running, so its still frame is deleted only once the platform is
  /// done writing it; no caller ever sees that file.
  static Future<SystemVideoInfo?> read(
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
      final info = switch (answered.$1) {
        final result? => _infoOf(result, thumbnailPath),
        null => null,
      };
      if (info?.thumbnail == null) {
        await _deleteThumbnail(thumbnailPath);
      }
      return info;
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

  static SystemVideoInfo? _infoOf(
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
    return SystemVideoInfo(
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
          ? (
              path: thumbnailPath,
              width: thumbnailWidth,
              height: thumbnailHeight,
            )
          : null,
    );
  }
}
