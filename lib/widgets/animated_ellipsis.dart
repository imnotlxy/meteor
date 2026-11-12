import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/motion.dart';

/// Three dots that appear one after another and start over, after text that
/// describes something ongoing such as typing. Hidden dots keep their space
/// so the text never shifts; with animations disabled it shows a still "…".
class AnimatedEllipsis extends StatefulWidget {
  final TextStyle? style;

  const AnimatedEllipsis({super.key, this.style});

  @override
  State<AnimatedEllipsis> createState() => _AnimatedEllipsisState();
}

class _AnimatedEllipsisState extends State<AnimatedEllipsis>
    with SingleTickerProviderStateMixin {
  static const _dotCount = 3;

  // Made only once the dots move, so a still ellipsis never has a ticker.
  AnimationController? _loop;

  bool _isStill = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isStill = Motion.of(context).isReduced;
    if (_isStill) {
      _loop?.stop();
      return;
    }
    final loop = _loop ??= AnimationController(
      vsync: this,
      duration: Motion.ellipsisLoop,
    );
    if (!loop.isAnimating) loop.repeat();
  }

  @override
  void dispose() {
    _loop?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    if (_isStill) {
      return ExcludeSemantics(child: Text('…', maxLines: 1, style: style));
    }
    final loop = _loop!;
    final hiddenStyle = style.copyWith(
      color: style.color?.withValues(alpha: 0),
    );
    return ExcludeSemantics(
      child: AnimatedBuilder(
        animation: loop,
        builder: (context, _) {
          final shownDots = (loop.value * (_dotCount + 1)).floor();
          return Text.rich(
            TextSpan(
              children: [
                for (var dot = 0; dot < _dotCount; dot++)
                  TextSpan(
                    text: '.',
                    style: dot < shownDots ? style : hiddenStyle,
                  ),
              ],
            ),
            maxLines: 1,
            style: style,
          );
        },
      ),
    );
  }
}
