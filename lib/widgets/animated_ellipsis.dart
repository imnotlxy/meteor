import 'package:material_ui/material_ui.dart';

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

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  bool _isStill = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isStill = MediaQuery.disableAnimationsOf(context);
    if (_isStill) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(widget.style);
    if (_isStill) {
      return ExcludeSemantics(child: Text('…', maxLines: 1, style: style));
    }
    final hiddenStyle = style.copyWith(
      color: style.color?.withValues(alpha: 0),
    );
    return ExcludeSemantics(
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final shownDots = (_controller.value * (_dotCount + 1)).floor();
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
