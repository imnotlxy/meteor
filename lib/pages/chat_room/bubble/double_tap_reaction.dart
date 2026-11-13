part of 'message_bubble.dart';

/// Reacts to a message when its bubble is tapped twice, with the emoji of
/// the settings; nothing is recognized while the setting is off or the
/// message can't take that emoji.
///
/// It listens for plain taps and counts them, rather than for a double tap:
/// a double tap recognizer keeps every tap on the bubble undecided until the
/// second one can no longer come, which would hold back the links, images
/// and other things in the bubble that answer a single tap. A plain tap never
/// outlasts the pointer, and loses to whatever is tapped inside the bubble,
/// which is also how double-clicking selectable text keeps selecting a word.
class _DoubleTapReaction extends StatefulWidget {
  /// Whether tapping twice could toggle this emoji on the message.
  final bool Function(String emoji) canReactWith;

  /// Called with the emoji and where on the screen the second tap landed,
  /// and answers whether the reaction was toggled.
  final bool Function(String emoji, Offset globalPosition) onReact;
  final Widget child;

  const _DoubleTapReaction({
    required this.canReactWith,
    required this.onReact,
    required this.child,
  });

  @override
  State<_DoubleTapReaction> createState() => _DoubleTapReactionState();
}

class _DoubleTapReactionState extends State<_DoubleTapReaction> {
  Offset? _firstTapPosition;
  Timer? _secondTapDeadline;
  int? _secondTapPointer;

  @override
  void dispose() {
    _secondTapDeadline?.cancel();
    super.dispose();
  }

  void _forgetFirstTap() {
    _secondTapDeadline?.cancel();
    _secondTapDeadline = null;
    _firstTapPosition = null;
    _secondTapPointer = null;
  }

  /// The second tap only has to start in time, as with the system's double
  /// tap, so the pointer coming down says when: a tap reports its start late
  /// while other gestures are still possible.
  void _handlePointerDown(PointerDownEvent event) {
    final firstTapPosition = _firstTapPosition;
    if (firstTapPosition == null) {
      return;
    }
    final isNearFirstTap =
        (event.position - firstTapPosition).distance <= kDoubleTapSlop;
    if (_secondTapPointer == null && isNearFirstTap) {
      _secondTapDeadline?.cancel();
      _secondTapDeadline = null;
      _secondTapPointer = event.pointer;
    } else {
      _forgetFirstTap();
    }
  }

  void _handlePointerLost(int pointer) {
    if (pointer == _secondTapPointer) {
      _forgetFirstTap();
    }
  }

  void _handleTapUp(PointerUpEvent up, String emoji) {
    final isSecondTap = up.pointer == _secondTapPointer;
    _forgetFirstTap();
    if (!isSecondTap) {
      _firstTapPosition = up.position;
      _secondTapDeadline = Timer(kDoubleTapTimeout, _forgetFirstTap);
      return;
    }
    final hasToggled = widget.onReact(emoji, up.position);
    // The mouse is the only kind a trackpad's click arrives as.
    if (hasToggled && up.kind == PointerDeviceKind.mouse) {
      unawaited(Trackpad.playAlignmentHaptic());
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.maybeOf(context);
    final emoji = settings != null && settings.doubleTapReactionEnabled
        ? settings.doubleTapReactionEmoji
        : null;
    if (emoji == null || !widget.canReactWith(emoji)) {
      _forgetFirstTap();
      return widget.child;
    }
    return RawGestureDetector(
      excludeFromSemantics: true,
      gestures: {
        _CountedTapRecognizer:
            GestureRecognizerFactoryWithHandlers<_CountedTapRecognizer>(
              () => _CountedTapRecognizer(debugOwner: this),
              (recognizer) => recognizer
                ..onPointerDown = _handlePointerDown
                ..onPointerLost = _handlePointerLost
                ..onOtherButtonDown = _forgetFirstTap
                ..onTapUp = (up) => _handleTapUp(up, emoji),
            ),
      },
      child: widget.child,
    );
  }
}

/// A tap of the primary button that names its pointer, and tells of every
/// pointer that will not become a tap. A [TapGestureRecognizer] only reports
/// a cancel after it reported the start, which it has not yet when something
/// inside the bubble takes the pointer at once.
class _CountedTapRecognizer extends BaseTapGestureRecognizer {
  _CountedTapRecognizer({super.debugOwner})
    : super(allowedButtonsFilter: _isPrimaryButton);

  void Function(PointerDownEvent down)? onPointerDown;
  void Function(int pointer)? onPointerLost;
  VoidCallback? onOtherButtonDown;
  void Function(PointerUpEvent up)? onTapUp;

  static bool _isPrimaryButton(int buttons) => buttons == kPrimaryButton;

  @override
  String get debugDescription => 'counted tap';

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    onPointerDown?.call(event);
  }

  @override
  void handleNonAllowedPointer(PointerDownEvent event) {
    super.handleNonAllowedPointer(event);
    onOtherButtonDown?.call();
  }

  @override
  void rejectGesture(int pointer) {
    super.rejectGesture(pointer);
    onPointerLost?.call(pointer);
  }

  @override
  void handleTapDown({required PointerDownEvent down}) {}

  @override
  void handleTapUp({
    required PointerDownEvent down,
    required PointerUpEvent up,
  }) {
    onTapUp?.call(up);
  }

  @override
  void handleTapCancel({
    required PointerDownEvent down,
    PointerCancelEvent? cancel,
    required String reason,
  }) {
    onPointerLost?.call(down.pointer);
  }
}
