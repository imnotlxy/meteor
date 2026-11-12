import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Three dots that hop one after another, the way a chat shows that someone
/// is writing. They only repaint themselves, hold still without a ticker
/// under reduced motion, and stop ticking wherever a [TickerMode] turns
/// tickers off.
class TypingDots extends StatefulWidget {
  static const double dotDiameter = 5;
  static const double dotGap = 4;
  static const double hopHeight = 3;
  static const Size size = Size(
    dotDiameter * dotCount + dotGap * (dotCount - 1),
    dotDiameter + hopHeight * 2,
  );
  static const int dotCount = 3;

  final Color color;

  const TypingDots({super.key, required this.color});

  /// How far the dot at [index] is through its hop, from 0 at rest to 1 at
  /// the top, when the cycle is at [cycle] of its period.
  static double liftAt(double cycle, int index) {
    const hopShare = 0.5;
    const stagger = 0.16;
    final phase = (cycle - index * stagger) % 1.0;
    return phase < hopShare ? math.sin(math.pi * phase / hopShare) : 0;
  }

  @override
  State<TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<TypingDots>
    with SingleTickerProviderStateMixin {
  // Made only once the dots hop, so still dots never have a ticker.
  AnimationController? _cycle;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      _cycle?.stop();
      return;
    }
    final cycle = _cycle ??= AnimationController(
      vsync: this,
      duration: Motion.typingLoop,
    );
    if (!cycle.isAnimating) cycle.repeat();
  }

  @override
  void dispose() {
    _cycle?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: CustomPaint(
          size: TypingDots.size,
          painter: _TypingDotsPainter(
            color: widget.color,
            cycle: Motion.of(context).isReduced ? null : _cycle,
          ),
        ),
      ),
    );
  }
}

class _TypingDotsPainter extends CustomPainter {
  static const double _restingOpacity = 0.45;
  static const double _stillOpacity = 0.7;

  final Color color;

  /// Null when the dots hold still.
  final Animation<double>? cycle;

  _TypingDotsPainter({required this.color, required this.cycle})
    : super(repaint: cycle);

  @override
  void paint(Canvas canvas, Size size) {
    const radius = TypingDots.dotDiameter / 2;
    final cycle = this.cycle;
    final paint = Paint();
    for (var index = 0; index < TypingDots.dotCount; index++) {
      final lift = cycle == null ? 0.0 : TypingDots.liftAt(cycle.value, index);
      final opacity = cycle == null
          ? _stillOpacity
          : _restingOpacity + (1 - _restingOpacity) * lift;
      paint.color = color.withValues(alpha: color.a * opacity);
      canvas.drawCircle(
        Offset(
          radius + index * (TypingDots.dotDiameter + TypingDots.dotGap),
          size.height / 2 - lift * TypingDots.hopHeight,
        ),
        radius,
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_TypingDotsPainter oldDelegate) =>
      color != oldDelegate.color || cycle != oldDelegate.cycle;
}
