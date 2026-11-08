part of 'chat_room_page.dart';

@visibleForTesting
Widget videoMessageContentForTesting({
  required String roomId,
  required ChatMessage message,
}) => _VideoMessageContent(
  roomId: roomId,
  message: message,
  content: message.content as VideoContent,
  size: _HistoryExtentEstimator.videoPreviewSize(message, 320),
  bodyStyle: const TextStyle(),
);

@visibleForTesting
Widget imageMessageContentForTesting({
  required String roomId,
  required ChatMessage message,
  Size size = const Size(240, 180),
  ValueChanged<ChatMessage>? onOpenImage,
}) => _ImageMessageContent(
  roomId: roomId,
  message: message,
  image: message.image!,
  imageSize: size,
  imageBorderRadius: BorderRadius.zero,
  bodyStyle: const TextStyle(),
  onOpenImage: onOpenImage ?? (_) {},
);

class _ImageMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;

  /// The image or sticker of [message].
  final ChatImage image;
  final Size imageSize;
  final BorderRadius imageBorderRadius;
  final TextStyle bodyStyle;
  final ValueChanged<ChatMessage> onOpenImage;
  final ValueChanged<String>? onMentionTap;
  final MentionColors? mentionColors;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const _ImageMessageContent({
    required this.roomId,
    required this.message,
    required this.image,
    required this.imageSize,
    required this.imageBorderRadius,
    required this.bodyStyle,
    required this.onOpenImage,
    this.onMentionTap,
    this.mentionColors,
    this.linkColor,
    this.bodyTrailingInset,
  });

  @override
  Widget build(BuildContext context) {
    // Stickers always play, as they always have: they are fetched whole
    // and stand in for a reaction rather than a picture.
    final copy = message.isSticker
        ? TimelineImageCopy.thumbnail
        : MediaAutoplay.imageCopyFor(
            mimeType: image.mimeType,
            isAnimated: image.isAnimated,
            size: image.size,
            isEncrypted: image.plainUrl == null,
            hasAttachedThumbnail: image.thumbnailSource != null,
          );
    final openImage = message.isSticker ? null : () => onOpenImage(message);
    Widget preview({required bool playsAnimation, VoidCallback? onTap}) =>
        MessageImagePreview(
          roomId: roomId,
          imageSource: image.source,
          imageThumbnailSource: image.thumbnailSource,
          blurhash: image.blurhash,
          width: imageSize.width,
          height: imageSize.height,
          borderRadius: imageBorderRadius,
          isSticker: message.isSticker,
          copy: copy,
          playsAnimation: playsAnimation,
          semanticLabel: message.isSticker ? message.body : null,
          onTap: onTap,
          retriesOnTap: message.isSticker,
        );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: imageBorderRadius,
          child: MediaPreviewGate(
            roomId: roomId,
            messageId: message.id,
            isOwn: message.isMe,
            kind: HiddenMediaKind.image,
            width: imageSize.width,
            height: imageSize.height,
            builder: (context) => _MediaSpoilerCover(
              messageId: message.id,
              isSpoiler: message.spoiler != null,
              reason: message.spoiler?.reason,
              child: switch (copy) {
                TimelineImageCopy.thumbnail || TimelineImageCopy.none =>
                  preview(playsAnimation: message.isSticker, onTap: openImage),
                TimelineImageCopy.original ||
                TimelineImageCopy.animatedThumbnail => _AnimationAutoplay(
                  builder: (context, plays, playOnTap) => preview(
                    playsAnimation: plays,
                    onTap: playOnTap ?? openImage,
                  ),
                ),
              },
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
            mentionColors: mentionColors,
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

  /// The content of [message].
  final VideoContent content;
  final Size size;
  final TextStyle bodyStyle;
  final ValueChanged<String>? onMentionTap;
  final MentionColors? mentionColors;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const _VideoMessageContent({
    required this.roomId,
    required this.message,
    required this.content,
    required this.size,
    required this.bodyStyle,
    this.onMentionTap,
    this.mentionColors,
    this.linkColor,
    this.bodyTrailingInset,
  });

  PlayableVideo get _playable {
    final VideoContent(:file, :video) = content;
    return PlayableVideo(
      roomId: roomId,
      source: file.source,
      fileName: safeFileName(file.name),
      mimeType: file.mimeType,
      size: file.size,
      thumbnailSource: video.thumbnailSource,
      blurhash: video.blurhash,
      aspectRatio: video.aspectRatio,
    );
  }

  void _open(BuildContext context) {
    // Opening it is asking for it, so settings that tighten later leave it.
    MediaPreviewPolicy.instance.reveal(message.id);
    final playable = _playable;
    _MessageAudioPlaybackController.instance.stop();
    unawaited(
      // Media fills the window, not the detail pane the room may be in.
      Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute<void>(
          builder: (context) => VideoPlayerPage(video: playable),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final VideoContent(:file, :video, :spoiler) = content;
    final fileName = safeFileName(file.name);
    const borderRadius = BorderRadius.all(Radius.circular(12));
    final scrims = ScrimColors.of(context);
    final overlayForeground = scrims.onScrim;
    final overlayBackground = scrims.strong;
    final loopsInline = MediaAutoplay.loopsInline(message);
    final autoplays = _autoplaysAnimations(context);
    final still = VideoThumbnail(
      roomId: roomId,
      thumbnailSource: video.thumbnailSource,
      blurhash: video.blurhash,
      width: size.width,
      height: size.height,
      borderRadius: borderRadius,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: borderRadius,
          child: MediaPreviewGate(
            roomId: roomId,
            messageId: message.id,
            isOwn: message.isMe,
            kind: HiddenMediaKind.video,
            width: size.width,
            height: size.height,
            builder: (context) => _MediaSpoilerCover(
              messageId: message.id,
              isSpoiler: spoiler != null,
              reason: spoiler?.reason,
              child: SizedBox(
                width: size.width,
                height: size.height,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (loopsInline)
                      ViewportVisibilityBuilder(
                        builder: (context, isVisible) => InlineLoopingVideo(
                          video: _playable,
                          plays: isVisible && autoplays,
                          still: still,
                        ),
                      )
                    else
                      still,
                    Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        onTap: () => _open(context),
                        child: Semantics(
                          button: true,
                          label: context.l10n.messageVideoPlay(fileName),
                          child: loopsInline && autoplays
                              ? const SizedBox.expand()
                              : Center(
                                  child: _PlayBadge(
                                    foreground: overlayForeground,
                                    background: overlayBackground,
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
                          source: file.source,
                          fileName: file.name,
                          mimeType: file.mimeType,
                          size: file.size,
                          color: overlayForeground,
                        ),
                      ),
                    ),
                  ],
                ),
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
            mentionColors: mentionColors,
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

/// Whether GIFs, animated images and short videos play in the timeline on
/// their own: the user's setting, held back by the system's reduce-motion
/// setting.
bool _autoplaysAnimations(BuildContext context) =>
    (AppSettingsScope.maybeOf(context)?.autoplayAnimations ?? true) &&
    !MediaQuery.disableAnimationsOf(context);

/// Plays an animated image while it is on screen, if animations play on
/// their own (see [_autoplaysAnimations]). Otherwise holds its first frame
/// under a play badge; a tap plays it, even under reduce motion, and a
/// further tap does what tapping the image does.
class _AnimationAutoplay extends StatefulWidget {
  final Widget Function(
    BuildContext context,
    bool plays,
    VoidCallback? playOnTap,
  )
  builder;

  const _AnimationAutoplay({required this.builder});

  @override
  State<_AnimationAutoplay> createState() => _AnimationAutoplayState();
}

class _AnimationAutoplayState extends State<_AnimationAutoplay> {
  bool _isPlayRequested = false;

  void _play() => setState(() => _isPlayRequested = true);

  @override
  Widget build(BuildContext context) {
    final isHeld = !_isPlayRequested && !_autoplaysAnimations(context);
    return ViewportVisibilityBuilder(
      builder: (context, isVisible) {
        final image = widget.builder(
          context,
          isVisible && !isHeld,
          isHeld ? _play : null,
        );
        if (!isHeld) {
          return image;
        }
        return Semantics(
          button: true,
          label: context.l10n.messageAnimationPlay,
          child: Stack(
            alignment: Alignment.center,
            children: [
              image,
              IgnorePointer(
                child: _PlayBadge(
                  foreground: ScrimColors.of(context).onScrim,
                  background: ScrimColors.of(context).strong,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _PlayBadge extends StatelessWidget {
  final Color foreground;
  final Color background;

  const _PlayBadge({required this.foreground, required this.background});

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(color: background, shape: BoxShape.circle),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Icon(Icons.play_arrow_rounded, size: 32, color: foreground),
      ),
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
