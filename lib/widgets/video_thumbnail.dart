import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/blurhash_placeholder.dart';
import 'package:meteor/widgets/message_image_preview.dart';

/// A video's still frame, as the room media grid and message search show it,
/// or [VideoPlaceholder] when the video has none.
class VideoThumbnail extends StatelessWidget {
  final String roomId;
  final String? thumbnailSource;
  final String? blurhash;
  final double width;
  final double height;
  final BorderRadius borderRadius;

  const VideoThumbnail({
    super.key,
    required this.roomId,
    required this.thumbnailSource,
    required this.blurhash,
    required this.width,
    required this.height,
    this.borderRadius = BorderRadius.zero,
  });

  @override
  Widget build(BuildContext context) {
    final thumbnailSource = this.thumbnailSource;
    if (thumbnailSource == null) {
      return ClipRRect(
        borderRadius: borderRadius,
        child: SizedBox(
          width: width,
          height: height,
          child: VideoPlaceholder(blurhash: blurhash),
        ),
      );
    }
    // Servers cannot thumbnail videos, so the still frame is fetched whole.
    return MessageImagePreview(
      roomId: roomId,
      imageSource: thumbnailSource,
      imageThumbnailSource: null,
      blurhash: blurhash,
      width: width,
      height: height,
      borderRadius: borderRadius,
      fit: BoxFit.cover,
    );
  }
}

/// Stands in for a video without a still frame: its blurhash, if any, under
/// a film icon.
class VideoPlaceholder extends StatelessWidget {
  final String? blurhash;

  const VideoPlaceholder({super.key, required this.blurhash});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final icon = Center(
      child: Icon(Icons.movie_outlined, color: colorScheme.onSurfaceVariant),
    );
    final blurhash = this.blurhash;

    return ColoredBox(
      color: colorScheme.surfaceContainerHighest,
      child: blurhash == null
          ? icon
          : BlurhashPlaceholder(blurhash: blurhash, fallback: icon),
    );
  }
}

/// Marks a picture as a video with a play icon and, if known, its duration.
class VideoBadge extends StatelessWidget {
  final Duration? duration;

  const VideoBadge({super.key, required this.duration});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final foreground = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final duration = this.duration;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.scrim.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: duration == null
            ? const EdgeInsets.all(1)
            : const EdgeInsetsDirectional.fromSTEB(2, 1, 6, 1),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.play_arrow_rounded, size: 16, color: foreground),
            if (duration != null)
              Text(
                formatMediaDuration(duration),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: foreground,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// `m:ss`, the way media players show a position or length.
String formatMediaDuration(Duration duration) {
  final totalSeconds = duration.inSeconds < 0 ? 0 : duration.inSeconds;
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}
