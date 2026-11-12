part of 'message_list.dart';

/// Eases the row of a message that just arrived into place: it fades in
/// while it rises the last few pixels. Only what it is painted with changes,
/// so the row has its height from the start and the list is laid out once.
///
/// Whether the row [enters] is read when it is first built. A row built for
/// any other reason, such as scrolling to it, is the bare [child].
class MessageRowEntrance extends StatefulWidget {
  /// How far below its place the row starts.
  static const double rise = 12;

  final bool enters;
  final Widget child;

  const MessageRowEntrance({
    super.key,
    required this.enters,
    required this.child,
  });

  @override
  State<MessageRowEntrance> createState() => _MessageRowEntranceState();
}

class _MessageRowEntranceState extends State<MessageRowEntrance>
    with SingleTickerProviderStateMixin {
  static final Tween<Offset> _rise = Tween<Offset>(
    begin: const Offset(0, MessageRowEntrance.rise),
    end: Offset.zero,
  );

  /// Decided once: a row that entered keeps the transition around its child
  /// afterwards, so that the child is not built anew when it ends.
  late final bool _entered = widget.enters;
  AnimationController? _controller;
  Animation<double> _progress = kAlwaysCompleteAnimation;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_entered || _controller != null) {
      return;
    }
    final duration = Motion.of(context).short4;
    if (duration == Duration.zero) {
      return;
    }
    final controller = _controller = AnimationController(
      vsync: this,
      duration: duration,
    );
    _progress = CurvedAnimation(parent: controller, curve: Motion.enter);
    unawaited(controller.forward());
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_entered) {
      return widget.child;
    }
    return FadeTransition(
      opacity: _progress,
      child: AnimatedBuilder(
        animation: _progress,
        builder: (context, child) => Transform.translate(
          offset: _rise.evaluate(_progress),
          child: child,
        ),
        child: widget.child,
      ),
    );
  }
}
