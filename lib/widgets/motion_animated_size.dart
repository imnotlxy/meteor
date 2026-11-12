import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// [AnimatedSize] that follows reduced motion by taking [child]'s size at
/// once. [AnimatedSize] cannot do that with a zero duration: its animation
/// would end during its own layout and ask for that layout again.
class MotionAnimatedSize extends StatelessWidget {
  const MotionAnimatedSize({
    super.key,
    required this.duration,
    this.alignment = Alignment.center,
    required this.child,
  });

  /// A step of [Motion], so it is zero under reduced motion.
  final Duration duration;
  final AlignmentGeometry alignment;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (duration == Duration.zero) {
      return child;
    }
    return AnimatedSize(
      duration: duration,
      curve: Motion.inPlace,
      alignment: alignment,
      child: child,
    );
  }
}
