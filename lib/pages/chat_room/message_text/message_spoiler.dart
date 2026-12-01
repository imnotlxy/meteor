part of 'message_text.dart';

/// Spoilers the user has revealed during this session of the account.
///
/// Message bubbles are rebuilt whenever they scroll back into view, so the
/// reveal state lives here, keyed by message, instead of in widget state. It
/// is deliberately not persisted: spoilers are masked again after a restart.
class SpoilerReveals extends ChangeNotifier {
  static const int _maxEntries = 4096;
  static final of = AccountPart<SpoilerReveals>((_) => SpoilerReveals._());

  final LinkedHashSet<String> _revealed = LinkedHashSet<String>();

  SpoilerReveals._();

  bool isRevealed(String? key) => key != null && _revealed.contains(key);

  void reveal(String key) {
    if (!_revealed.add(key)) {
      return;
    }
    while (_revealed.length > _maxEntries) {
      _revealed.remove(_revealed.first);
    }
    notifyListeners();
  }
}

String textSpoilerScope(ChatMessage message) => '${message.id}/text';

String _mediaSpoilerKey(String messageId) => '$messageId/media';

bool isMediaSpoilerHidden(
  SpoilerReveals reveals, {
  required String messageId,
  required bool isSpoiler,
}) {
  return isSpoiler && !reveals.isRevealed(_mediaSpoilerKey(messageId));
}

/// Media that [MediaPreviewPolicy] keeps behind a placeholder; the gallery
/// leaves it out like a hidden spoiler.
bool isMediaPreviewHidden(
  MediaPreviewPolicy policy, {
  required String roomId,
  required String messageId,
  required bool isOwn,
}) => !policy.shows(roomId: roomId, messageId: messageId, isOwn: isOwn);

String _spoilerSemanticsLabel(
  AppLocalizations l10n,
  String? reason, {
  bool isImage = false,
}) {
  final trimmed = reason?.trim() ?? '';
  if (isImage) {
    return trimmed.isEmpty
        ? l10n.spoilerImageTapToReveal
        : l10n.spoilerImageWithReasonTapToReveal(trimmed);
  }
  return trimmed.isEmpty
      ? l10n.spoilerTapToReveal
      : l10n.spoilerWithReasonTapToReveal(trimmed);
}

class _MessageSpoilerRange {
  final int index;
  final int start;
  final int end;
  final String reason;

  const _MessageSpoilerRange({
    required this.index,
    required this.start,
    required this.end,
    required this.reason,
  });

  String semanticsLabel(AppLocalizations l10n) =>
      _spoilerSemanticsLabel(l10n, reason);
}

/// Paints a speckled mask over the line boxes of hidden spoiler text.
class _SpoilerMaskPainter extends CustomPainter {
  final GlobalKey paragraphKey;
  final Offset paragraphOffset;
  final List<_MessageSpoilerRange> spoilers;
  final Color color;

  const _SpoilerMaskPainter({
    required this.paragraphKey,
    required this.paragraphOffset,
    required this.spoilers,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paragraph = paragraphKey.currentContext?.findRenderObject();
    if (paragraph is! RenderParagraph || !paragraph.hasSize) {
      return;
    }
    final fill = Paint()..color = color.withValues(alpha: 0.32);
    final speckle = Paint()..color = color.withValues(alpha: 0.7);
    for (final spoiler in spoilers) {
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: spoiler.start, extentOffset: spoiler.end),
      );
      final random = math.Random(spoiler.index * 7919 + spoiler.start);
      for (final box in boxes) {
        final rect = box.toRect().shift(paragraphOffset).inflate(1);
        if (rect.width <= 0 || rect.height <= 0) {
          continue;
        }
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(4)),
          fill,
        );
        final speckles = (rect.width * rect.height / 18).ceil();
        for (var i = 0; i < speckles; i++) {
          canvas.drawCircle(
            Offset(
              rect.left + 2 + random.nextDouble() * math.max(0, rect.width - 4),
              rect.top + 2 + random.nextDouble() * math.max(0, rect.height - 4),
            ),
            0.6 + random.nextDouble() * 0.7,
            speckle,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SpoilerMaskPainter oldDelegate) {
    return oldDelegate.paragraphKey != paragraphKey ||
        oldDelegate.paragraphOffset != paragraphOffset ||
        !listEquals(oldDelegate.spoilers, spoilers) ||
        oldDelegate.color != color;
  }
}

/// Covers MSC4193 spoiler media with a heavy blur and a "Spoiler" chip until
/// tapped; while hidden it swallows taps so the gallery cannot be opened.
///
/// Revealing fades the cover away over the media. The blur is not animated,
/// which would filter the media anew on every frame: the cover as it was
/// shown is taken as a picture, and that picture fades out over the media.
class MediaSpoilerCover extends StatefulWidget {
  final String messageId;
  final bool isSpoiler;
  final String? reason;
  final Widget child;

  const MediaSpoilerCover({
    super.key,
    required this.messageId,
    required this.isSpoiler,
    required this.reason,
    required this.child,
  });

  @override
  State<MediaSpoilerCover> createState() => _MediaSpoilerCoverState();
}

class _MediaSpoilerCoverState extends State<MediaSpoilerCover>
    with TickerProviderStateMixin {
  final GlobalKey _coverKey = GlobalKey();

  /// The cover as it was last shown, fading out while it is revealed.
  ui.Image? _coverPicture;
  AnimationController? _fade;

  late final SpoilerReveals _reveals = context.account.part(SpoilerReveals.of);

  @override
  void initState() {
    super.initState();
    _reveals.addListener(_handleRevealsChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      _release();
    }
  }

  @override
  void dispose() {
    _reveals.removeListener(_handleRevealsChanged);
    _release();
    super.dispose();
  }

  void _handleRevealsChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  bool get _isHidden => isMediaSpoilerHidden(
    _reveals,
    messageId: widget.messageId,
    isSpoiler: widget.isSpoiler,
  );

  @override
  Widget build(BuildContext context) {
    if (!widget.isSpoiler) {
      return widget.child;
    }
    final isHidden = _isHidden;
    final reason = widget.reason?.trim() ?? '';
    final coverPicture = _coverPicture;
    final fade = _fade;
    // The media keeps its place in the tree whether it is hidden or not, so
    // revealing it does not load it again.
    return Semantics(
      button: isHidden ? true : null,
      label: isHidden
          ? _spoilerSemanticsLabel(context.l10n, reason, isImage: true)
          : null,
      excludeSemantics: isHidden,
      onTap: isHidden ? _reveal : null,
      child: MouseRegion(
        cursor: isHidden ? SystemMouseCursors.click : MouseCursor.defer,
        child: GestureDetector(
          behavior: isHidden
              ? HitTestBehavior.opaque
              : HitTestBehavior.deferToChild,
          onTap: isHidden ? _reveal : null,
          child: Stack(
            alignment: Alignment.center,
            children: [
              RepaintBoundary(
                key: _coverKey,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    ClipRect(
                      clipBehavior: isHidden ? Clip.hardEdge : Clip.none,
                      child: ImageFiltered(
                        enabled: isHidden,
                        imageFilter: ui.ImageFilter.blur(
                          sigmaX: 36,
                          sigmaY: 36,
                          tileMode: TileMode.decal,
                        ),
                        child: IgnorePointer(
                          ignoring: isHidden,
                          child: widget.child,
                        ),
                      ),
                    ),
                    if (isHidden) ...[
                      Positioned.fill(
                        child: ColoredBox(color: ScrimColors.of(context).dim),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: _SpoilerChip(reason: reason),
                      ),
                    ],
                  ],
                ),
              ),
              if (coverPicture != null && fade != null)
                Positioned.fill(
                  child: IgnorePointer(
                    child: FadeTransition(
                      opacity: fade.drive(
                        Tween<double>(
                          begin: 1,
                          end: 0,
                        ).chain(CurveTween(curve: Motion.inPlace)),
                      ),
                      child: RawImage(image: coverPicture, fit: BoxFit.fill),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _reveal() {
    _fadeOutCover();
    _reveals.reveal(_mediaSpoilerKey(widget.messageId));
  }

  void _fadeOutCover() {
    final duration = Motion.of(context).short4;
    final picture = duration == Duration.zero ? null : _takeCoverPicture();
    if (picture == null) {
      return;
    }
    _release();
    _coverPicture = picture;
    _fade = AnimationController(vsync: this, duration: duration)
      ..addStatusListener((status) {
        if (status.isCompleted) {
          setState(_release);
        }
      })
      ..forward();
  }

  /// The cover as it is on screen, or null when it has not been painted.
  ui.Image? _takeCoverPicture() {
    final boundary = _coverKey.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary || !boundary.hasSize) {
      return null;
    }
    // A cover the user taps has been painted; a debug build checks that its
    // picture is current, which a cover that just changed beneath may not be.
    var isPaintedAsShown = true;
    assert(() {
      isPaintedAsShown = !boundary.debugNeedsPaint;
      return true;
    }());
    if (!isPaintedAsShown) {
      return null;
    }
    return boundary.toImageSync(
      pixelRatio: MediaQuery.devicePixelRatioOf(context),
    );
  }

  void _release() {
    _fade?.dispose();
    _fade = null;
    _coverPicture?.dispose();
    _coverPicture = null;
  }
}

class _SpoilerChip extends StatelessWidget {
  final String reason;

  const _SpoilerChip({required this.reason});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Chip(
      avatar: Icon(
        Icons.visibility_off_outlined,
        size: 18,
        color: colorScheme.onSecondaryContainer,
      ),
      label: Text(
        reason.isEmpty
            ? context.l10n.spoilerLabel
            : context.l10n.spoilerLabelWithReason(reason),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      labelStyle: TextStyle(color: colorScheme.onSecondaryContainer),
      backgroundColor: colorScheme.secondaryContainer,
      side: BorderSide.none,
      visualDensity: VisualDensity.compact,
    );
  }
}

@visibleForTesting
Widget mediaSpoilerCoverForTesting({
  required String messageId,
  required bool isSpoiler,
  String? reason,
  required Widget child,
}) {
  return MediaSpoilerCover(
    messageId: messageId,
    isSpoiler: isSpoiler,
    reason: reason,
    child: child,
  );
}
