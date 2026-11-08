part of 'chat_room_page.dart';

/// Spoilers the user has revealed during this app session.
///
/// Message bubbles are rebuilt whenever they scroll back into view, so the
/// reveal state lives here, keyed by message, instead of in widget state. It
/// is deliberately not persisted: spoilers are masked again after a restart.
class _SpoilerReveals extends ChangeNotifier {
  static const int _maxEntries = 4096;
  static final _SpoilerReveals instance = _SpoilerReveals._();

  final LinkedHashSet<String> _revealed = LinkedHashSet<String>();

  _SpoilerReveals._();

  void clear() {
    _revealed.clear();
  }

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

String _textSpoilerScope(ChatMessage message) => '${message.id}/text';

String _mediaSpoilerKey(String messageId) => '$messageId/media';

bool _isMediaSpoilerHidden({
  required String messageId,
  required bool isSpoiler,
}) {
  return isSpoiler &&
      !_SpoilerReveals.instance.isRevealed(_mediaSpoilerKey(messageId));
}

/// Media that [MediaPreviewPolicy] keeps behind a placeholder; the gallery
/// leaves it out like a hidden spoiler.
bool _isMediaPreviewHidden({
  required String roomId,
  required String messageId,
  required bool isOwn,
}) => !MediaPreviewPolicy.instance.shows(
  roomId: roomId,
  messageId: messageId,
  isOwn: isOwn,
);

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
class _MediaSpoilerCover extends StatefulWidget {
  final String messageId;
  final bool isSpoiler;
  final String? reason;
  final Widget child;

  const _MediaSpoilerCover({
    required this.messageId,
    required this.isSpoiler,
    required this.reason,
    required this.child,
  });

  @override
  State<_MediaSpoilerCover> createState() => _MediaSpoilerCoverState();
}

class _MediaSpoilerCoverState extends State<_MediaSpoilerCover> {
  @override
  void initState() {
    super.initState();
    _SpoilerReveals.instance.addListener(_handleRevealsChanged);
  }

  @override
  void dispose() {
    _SpoilerReveals.instance.removeListener(_handleRevealsChanged);
    super.dispose();
  }

  void _handleRevealsChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  bool get _isHidden => _isMediaSpoilerHidden(
    messageId: widget.messageId,
    isSpoiler: widget.isSpoiler,
  );

  @override
  Widget build(BuildContext context) {
    if (!_isHidden) {
      return widget.child;
    }
    final colorScheme = Theme.of(context).colorScheme;
    final reason = widget.reason?.trim() ?? '';
    return Semantics(
      button: true,
      label: _spoilerSemanticsLabel(context.l10n, reason, isImage: true),
      excludeSemantics: true,
      onTap: _reveal,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _reveal,
          child: Stack(
            alignment: Alignment.center,
            children: [
              ClipRect(
                child: ImageFiltered(
                  imageFilter: ui.ImageFilter.blur(
                    sigmaX: 36,
                    sigmaY: 36,
                    tileMode: TileMode.decal,
                  ),
                  child: IgnorePointer(child: widget.child),
                ),
              ),
              Positioned.fill(
                child: ColoredBox(color: ScrimColors.of(context).dim),
              ),
              Padding(
                padding: const EdgeInsets.all(12),
                child: Chip(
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
                  labelStyle: TextStyle(
                    color: colorScheme.onSecondaryContainer,
                  ),
                  backgroundColor: colorScheme.secondaryContainer,
                  side: BorderSide.none,
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _reveal() {
    _SpoilerReveals.instance.reveal(_mediaSpoilerKey(widget.messageId));
  }
}

@visibleForTesting
Widget mediaSpoilerCoverForTesting({
  required String messageId,
  required bool isSpoiler,
  String? reason,
  required Widget child,
}) {
  return _MediaSpoilerCover(
    messageId: messageId,
    isSpoiler: isSpoiler,
    reason: reason,
    child: child,
  );
}
