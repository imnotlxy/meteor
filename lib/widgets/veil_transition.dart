import 'package:flutter/widgets.dart';

/// Fades its child in or out over a ground of one plain [color], by painting
/// less or more of that color over it. On such a ground this looks the same
/// as changing the child's opacity, but the child is never drawn into an
/// offscreen layer first, which costs the raster thread whole frames when
/// the child is a timeline or the layer is new.
class VeilTransition extends StatelessWidget {
  const VeilTransition({
    required this.shown,
    required this.color,
    required this.child,
    super.key,
  });

  /// How much of the child shows, from 0 to 1.
  final Animation<double> shown;

  /// The color of what the child lies on.
  final Color color;

  final Widget child;

  @override
  Widget build(BuildContext context) => CustomPaint(
    foregroundPainter: _VeilPainter(shown: shown, color: color),
    child: RepaintBoundary(child: child),
  );
}

class _VeilPainter extends CustomPainter {
  _VeilPainter({required this.shown, required this.color})
    : super(repaint: shown);

  final Animation<double> shown;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final hidden = 1 - shown.value;
    if (hidden > 0) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()..color = color.withValues(alpha: color.a * hidden),
      );
    }
  }

  @override
  bool shouldRepaint(_VeilPainter oldDelegate) =>
      shown != oldDelegate.shown || color != oldDelegate.color;
}
