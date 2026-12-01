import 'package:meteor/models/generated/events.g.dart';

export 'package:meteor/models/generated/commands_messages.g.dart'
    show VideoThumbnailFile;
export 'package:meteor/models/generated/events.g.dart' show MediaFileProgress;

/// What the user interface asks of a [MediaFileProgress].
extension MediaFileProgressReading on MediaFileProgress {
  double? get fraction {
    final total = this.total;
    if (total == null || total <= 0) {
      return null;
    }
    return (transferred / total).clamp(0, 1).toDouble();
  }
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
