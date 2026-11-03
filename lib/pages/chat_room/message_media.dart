part of 'chat_room_page.dart';

@visibleForTesting
Widget videoMessageContentForTesting({
  required String roomId,
  required ChatMessage message,
}) => _VideoMessageContent(
  roomId: roomId,
  message: message,
  size: _HistoryExtentEstimator.videoPreviewSize(message, 320),
  bodyStyle: const TextStyle(),
);

class _ImageMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final Size imageSize;
  final BorderRadius imageBorderRadius;
  final TextStyle bodyStyle;
  final ValueChanged<ChatMessage> onOpenImage;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const _ImageMessageContent({
    required this.roomId,
    required this.message,
    required this.imageSize,
    required this.imageBorderRadius,
    required this.bodyStyle,
    required this.onOpenImage,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.bodyTrailingInset,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: imageBorderRadius,
          child: _MediaSpoilerCover(
            messageId: message.id,
            isSpoiler: message.isSpoiler,
            reason: message.spoilerReason,
            child: MessageImagePreview(
              roomId: roomId,
              imageSource: message.imageSource!,
              imageThumbnailSource: message.imageThumbnailSource,
              blurhash: message.imageBlurhash,
              width: imageSize.width,
              height: imageSize.height,
              borderRadius: imageBorderRadius,
              isSticker: message.isSticker,
              semanticLabel: message.isSticker ? message.body : null,
              onTap: message.isSticker ? null : () => onOpenImage(message),
              retriesOnTap: message.isSticker,
            ),
          ),
        ),
        if (message.body.isNotEmpty && !message.isSticker) ...[
          const SizedBox(height: 8),
          _MessageText(
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            selectable: true,
            trailingInset: bodyTrailingInset,
            spoilerScope: _textSpoilerScope(message),
            detailsScope: _MessageDetailsScope.of(roomId, message),
            quotableMessageId: message.id,
          ),
        ],
      ],
    );
  }
}

/// A video's still frame with its length, a play button that opens the
/// player and a download button that saves the file either way.
class _VideoMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final Size size;
  final TextStyle bodyStyle;
  final ValueChanged<String>? onMentionTap;
  final Color? mentionColor;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const _VideoMessageContent({
    required this.roomId,
    required this.message,
    required this.size,
    required this.bodyStyle,
    this.onMentionTap,
    this.mentionColor,
    this.linkColor,
    this.bodyTrailingInset,
  });

  void _open(BuildContext context) {
    final video = message.video;
    final source = message.fileSource;
    if (video == null || source == null) {
      return;
    }
    _MessageAudioPlaybackController.instance.stop();
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (context) => VideoPlayerPage(
            video: PlayableVideo(
              roomId: roomId,
              source: source,
              fileName: safeFileName(message.fileName),
              mimeType: message.fileMimeType,
              size: message.fileSize,
              thumbnailSource: video.thumbnailSource,
              blurhash: video.blurhash,
              aspectRatio: video.aspectRatio,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final video = message.video!;
    final fileName = safeFileName(message.fileName);
    const borderRadius = BorderRadius.all(Radius.circular(12));
    final overlayForeground = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final overlayBackground = colorScheme.scrim.withValues(alpha: 0.55);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: borderRadius,
          child: _MediaSpoilerCover(
            messageId: message.id,
            isSpoiler: message.isSpoiler,
            reason: message.spoilerReason,
            child: SizedBox(
              width: size.width,
              height: size.height,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  VideoThumbnail(
                    roomId: roomId,
                    thumbnailSource: video.thumbnailSource,
                    blurhash: video.blurhash,
                    width: size.width,
                    height: size.height,
                    borderRadius: borderRadius,
                  ),
                  Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      onTap: () => _open(context),
                      child: Semantics(
                        button: true,
                        label: context.l10n.messageVideoPlay(fileName),
                        child: Center(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: overlayBackground,
                              shape: BoxShape.circle,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: Icon(
                                Icons.play_arrow_rounded,
                                size: 32,
                                color: overlayForeground,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (video.duration case final duration?)
                    PositionedDirectional(
                      start: 8,
                      bottom: 8,
                      child: IgnorePointer(
                        child: _VideoDurationLabel(
                          duration: duration,
                          foreground: overlayForeground,
                          background: overlayBackground,
                        ),
                      ),
                    ),
                  PositionedDirectional(
                    top: 4,
                    end: 4,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: overlayBackground,
                        shape: BoxShape.circle,
                      ),
                      child: _MediaDownloadButton(
                        roomId: roomId,
                        source: message.fileSource!,
                        fileName: message.fileName,
                        mimeType: message.fileMimeType,
                        size: message.fileSize,
                        color: overlayForeground,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (message.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          _MessageText(
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            selectable: true,
            trailingInset: bodyTrailingInset,
            spoilerScope: _textSpoilerScope(message),
            detailsScope: _MessageDetailsScope.of(roomId, message),
            quotableMessageId: message.id,
          ),
        ],
      ],
    );
  }
}

class _VideoDurationLabel extends StatelessWidget {
  final Duration duration;
  final Color foreground;
  final Color background;

  const _VideoDurationLabel({
    required this.duration,
    required this.foreground,
    required this.background,
  });

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          formatMediaDuration(duration),
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
            color: foreground,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}
