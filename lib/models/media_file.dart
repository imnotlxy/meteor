import 'package:meteor/models/json.dart';

/// How far `Hub.mediaFile` got fetching a message's media. Mirrors
/// `media_file_progress` in `native/hub/src/ffi/events.rs`.
class MediaFileProgress {
  final String source;
  final int transferred;
  final int? total;

  const MediaFileProgress({
    required this.source,
    required this.transferred,
    this.total,
  });

  double? get fraction {
    final total = this.total;
    if (total == null || total <= 0) {
      return null;
    }
    return (transferred / total).clamp(0, 1).toDouble();
  }

  factory MediaFileProgress.fromJson(JsonMap json) => MediaFileProgress(
    source: json.string('source'),
    transferred: json.integer('transferred'),
    total: json.integerOrNull('total'),
  );
}

/// A local copy of a message's media, which Rust's cache keeps until it is
/// released. Mirrors `MediaFileLease` in `native/meteor-dto/src/messages.rs`.
class MediaFileLease {
  final String path;
  final void Function() _onRelease;
  bool _released = false;

  MediaFileLease(this.path, this._onRelease);

  /// Lets the cache evict the copy. Only the first call does anything.
  void release() {
    if (_released) {
      return;
    }
    _released = true;
    _onRelease();
  }
}

/// A still frame taken from a video about to be sent, as `send_video`
/// expects it.
class VideoThumbnailFile {
  final String path;
  final String mimeType;
  final int width;
  final int height;

  const VideoThumbnailFile({
    required this.path,
    required this.mimeType,
    required this.width,
    required this.height,
  });

  JsonMap toJson() => {
    'path': path,
    'mimeType': mimeType,
    'width': width,
    'height': height,
  };
}
