import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/media_byte_cache.dart';

/// Which copy of a timeline image to fetch so that it can move if it is
/// animated.
enum TimelineImageCopy {
  /// A still server thumbnail, enough for images that do not move.
  thumbnail,

  /// The original file, which keeps every frame.
  original,

  /// A server thumbnail asked to keep its frames (MSC2705); servers without
  /// support answer with a still one. For encrypted media, which the server
  /// cannot thumbnail, the still thumbnail its sender attached. Never the
  /// original.
  animatedThumbnail,

  /// Nothing until the user opens it: encrypted media that may be animated,
  /// too large or of unknown size to download whole without a tap, and
  /// without an attached thumbnail.
  none,
}

/// Decides which timeline media plays on its own: GIFs and animated images,
/// and short videos that loop muted in place of a GIF.
abstract final class MediaAutoplay {
  /// The most a timeline item may download only because it scrolled into
  /// view, without being tapped: an eighth of the shared image budget, so a
  /// screenful of animated originals fits in [MediaByteCache] beside the
  /// avatars and thumbnails on screen instead of evicting them.
  static const int maxUntappedDownloadBytes =
      MediaByteCache.maxCachedBytes ~/ 8;

  /// Clips up to this long loop like a GIF; GIPHY, where many such clips come
  /// from, caps uploads at 15 seconds. Longer videos keep their still frame
  /// and play when tapped.
  static const Duration maxLoopingVideoDuration = Duration(seconds: 15);

  /// The most inline videos playing at once. Each holds a decoder and a
  /// texture; phones run out of hardware decoder instances quickly, and a
  /// timeline rarely shows more than a few video bubbles at a time. Videos
  /// beyond it keep their still frame until a player is free again.
  static const int maxInlineVideos = 3;

  /// Mimetypes that may hold an animation and that every platform's image
  /// decoder plays. PNG may hold one too (APNG), but most PNGs are still,
  /// so only a sender's MSC4230 flag fetches its original.
  static const Set<String> _mayBeAnimatedMimeTypes = {
    'image/gif',
    'image/webp',
  };

  /// [isAnimated] is the sender's MSC4230 flag, null when it did not say.
  /// [isEncrypted] and [hasAttachedThumbnail] tell whether a part of a large
  /// image can be had without downloading all of it.
  static TimelineImageCopy imageCopyFor({
    required String? mimeType,
    required bool? isAnimated,
    required int? size,
    required bool isEncrypted,
    required bool hasAttachedThumbnail,
  }) {
    final mayBeAnimated =
        isAnimated ?? _mayBeAnimatedMimeTypes.contains(_essence(mimeType));
    if (!mayBeAnimated) {
      return TimelineImageCopy.thumbnail;
    }
    if (size != null && size > 0 && size <= maxUntappedDownloadBytes) {
      return TimelineImageCopy.original;
    }
    if (isEncrypted && !hasAttachedThumbnail) {
      return TimelineImageCopy.none;
    }
    return TimelineImageCopy.animatedThumbnail;
  }

  /// Whether [message] is a video short enough to loop muted in the
  /// timeline: marked by its sender as a GIF-like clip, or of a known length
  /// up to [maxLoopingVideoDuration]. Matrix has no field for whether a video
  /// has sound, so length is what tells a clip from a recording; playing
  /// muted keeps it silent either way. Its size must be known and small
  /// enough to download without a tap.
  static bool loopsInline(ChatMessage message) {
    if (message.content case VideoContent(:final file, :final video)) {
      return _loopsInline(file, video);
    }
    return false;
  }

  static bool _loopsInline(ChatMediaFile file, ChatMessageVideo video) {
    final size = file.size;
    if (size == null) {
      return false;
    }
    if (size <= 0 || size > maxUntappedDownloadBytes) {
      return false;
    }
    final duration = video.duration;
    return video.loops ||
        (duration != null &&
            duration > Duration.zero &&
            duration <= maxLoopingVideoDuration);
  }

  static String? _essence(String? mimeType) =>
      mimeType?.split(';').first.trim().toLowerCase();
}
