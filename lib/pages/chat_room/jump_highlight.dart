part of 'chat_room_page.dart';

/// Which message was last jumped to (a reply quote, a pinned message, a
/// search result) and when, so its row can flash once.
///
/// The start time is kept rather than a one-shot trigger because the row may
/// only be laid out after the flash started, e.g. when the list materializes
/// it a frame later; it then joins the animation where it currently is.
class _JumpHighlightController extends ChangeNotifier {
  static const Duration duration = Duration(milliseconds: 1500);

  String? _messageId;
  Duration _startedAt = Duration.zero;
  final Stopwatch _clock = Stopwatch()..start();

  void flash(String messageId) {
    _messageId = messageId;
    _startedAt = _clock.elapsed;
    notifyListeners();
  }

  /// How far [messageId]'s flash has progressed (0 to 1), or null when it is
  /// not flashing.
  double? progressOf(String messageId) {
    if (_messageId != messageId) {
      return null;
    }
    final elapsed = _clock.elapsed - _startedAt;
    if (elapsed >= duration) {
      return null;
    }
    return elapsed.inMicroseconds / duration.inMicroseconds;
  }
}

/// Paints the flash behind a message row: a quick fade in, a short hold so
/// the eye can land on it, then a slow fade out, as in Telegram and Element X.
class _JumpHighlightBackground extends StatefulWidget {
  final _JumpHighlightController controller;
  final String messageId;

  const _JumpHighlightBackground({
    required this.controller,
    required this.messageId,
  });

  @override
  State<_JumpHighlightBackground> createState() =>
      _JumpHighlightBackgroundState();
}

class _JumpHighlightBackgroundState extends State<_JumpHighlightBackground>
    with SingleTickerProviderStateMixin {
  static final Animatable<double> _opacity = TweenSequence([
    TweenSequenceItem(
      tween: Tween(
        begin: 0.0,
        end: 1.0,
      ).chain(CurveTween(curve: Curves.easeOut)),
      weight: 10,
    ),
    TweenSequenceItem(tween: ConstantTween(1.0), weight: 25),
    TweenSequenceItem(
      tween: Tween(
        begin: 1.0,
        end: 0.0,
      ).chain(CurveTween(curve: Curves.easeInCubic)),
      weight: 65,
    ),
  ]);

  late final AnimationController _animation = AnimationController(
    vsync: this,
    duration: _JumpHighlightController.duration,
  );

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_sync);
    _sync();
  }

  @override
  void didUpdateWidget(covariant _JumpHighlightBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_sync);
      widget.controller.addListener(_sync);
    }
    if (oldWidget.controller != widget.controller ||
        oldWidget.messageId != widget.messageId) {
      _sync();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_sync);
    _animation.dispose();
    super.dispose();
  }

  void _sync() {
    final progress = widget.controller.progressOf(widget.messageId);
    if (progress == null) {
      _animation.value = 0;
      _animation.stop();
      return;
    }
    _animation.forward(from: progress);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, _) {
        final opacity = _animation.isAnimating
            ? _opacity.evaluate(_animation)
            : 0.0;
        return DecoratedBox(
          key: ValueKey('jump-highlight-${widget.messageId}'),
          decoration: BoxDecoration(
            color: colorScheme.tertiaryContainer.withValues(
              alpha: 0.85 * opacity,
            ),
            borderRadius: const BorderRadius.all(Radius.circular(16)),
          ),
        );
      },
    );
  }
}
