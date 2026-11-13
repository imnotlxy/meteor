import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/theme/motion.dart';

/// Takes a PIN of [length] digits from its own keys or the keyboard, showing
/// only how many are in. [onCompleted] gets the PIN once it is whole; the pad
/// takes nothing while that runs and starts empty again after it. A PIN
/// turned down shakes the dots first, which stay filled meanwhile, unless the
/// next digit comes sooner: that ends the shake and is the first of the next
/// PIN, so typing on right away loses nothing.
class PinPad extends StatefulWidget {
  const PinPad({
    required this.length,
    required this.onCompleted,
    this.enabled = true,
    this.corner,
    this.footer,
    super.key,
  });

  final int length;

  /// Answers whether the PIN was taken; false shakes the dots, except under
  /// reduced motion, where what the screen says about it has to do.
  final Future<bool> Function(String pin) onCompleted;
  final bool enabled;

  /// Takes the free place left of the zero, e.g. for a fingerprint button.
  final Widget? corner;

  /// Goes below the keys, inside the pad, so that the keyboard still types
  /// into the pad while something in it has the focus.
  final Widget? footer;

  static const keySize = 72.0;
  static const _keyGap = 16.0;

  @override
  State<PinPad> createState() => _PinPadState();
}

class _PinPadState extends State<PinPad> with SingleTickerProviderStateMixin {
  final _focusNode = FocusNode(debugLabel: 'PinPad');
  String _digits = '';
  bool _isSubmitting = false;

  /// Whether [_digits] are those of a PIN turned down, which stay on show
  /// while the dots shake.
  bool _isTurnedDown = false;
  late final AnimationController _shake = AnimationController(vsync: this);

  bool get _takesInput => widget.enabled && !_isSubmitting;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final motion = Motion.of(context);
    _shake.duration = motion.medium2;
    if (motion.isReduced && _isTurnedDown) {
      _forgetTurnedDown();
    }
  }

  @override
  void dispose() {
    _shake.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// Whether the shake ran to its end, which it does at once under reduced
  /// motion, where what the screen says about the PIN has to do.
  Future<bool> _shakeDots() async {
    try {
      await _shake.forward(from: 0).orCancel;
      return true;
    } on TickerCanceled {
      return false;
    }
  }

  void _forgetTurnedDown() {
    _shake.value = 0;
    _isTurnedDown = false;
    _digits = '';
  }

  Future<void> _addDigit(String digit) async {
    if (!_takesInput) {
      return;
    }
    if (_isTurnedDown) {
      _forgetTurnedDown();
    }
    if (_digits.length >= widget.length) {
      return;
    }
    setState(() => _digits += digit);
    if (_digits.length < widget.length) {
      return;
    }
    setState(() => _isSubmitting = true);
    var isTaken = true;
    try {
      isTaken = await widget.onCompleted(_digits);
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
          _isTurnedDown = !isTaken;
          if (isTaken) {
            _digits = '';
          }
        });
      }
    }
    // A shake cut short ended with the digit that cut it, which is on show
    // now and must stay.
    if (!isTaken && mounted && await _shakeDots() && mounted) {
      setState(_forgetTurnedDown);
    }
  }

  void _deleteDigit() {
    if (!_takesInput || _digits.isEmpty) {
      return;
    }
    if (_isTurnedDown) {
      setState(_forgetTurnedDown);
      return;
    }
    setState(() => _digits = _digits.substring(0, _digits.length - 1));
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      _deleteDigit();
      return KeyEventResult.handled;
    }
    final character = event.character;
    if (event is KeyDownEvent &&
        character != null &&
        character.length == 1 &&
        '0123456789'.contains(character)) {
      _addDigit(character);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final canDelete = _takesInput && _digits.isNotEmpty;
    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: _handleKey,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            container: true,
            label: l10n.appLockPinProgress(_digits.length, widget.length),
            liveRegion: true,
            child: _PinDots(
              length: widget.length,
              filled: _digits.length,
              shake: _shake,
            ),
          ),
          const SizedBox(height: 32),
          // The keyboard types into the pad as a whole, so a key that took
          // the focus when clicked would only swallow Enter and Space.
          ExcludeFocus(
            child: SizedBox(
              width: PinPad.keySize * 3 + PinPad._keyGap * 2,
              child: Wrap(
                spacing: PinPad._keyGap,
                runSpacing: PinPad._keyGap,
                children: [
                  for (var digit = 1; digit <= 9; digit++)
                    _DigitKey(
                      '$digit',
                      onPressed: _takesInput ? _addDigit : null,
                    ),
                  SizedBox.square(
                    dimension: PinPad.keySize,
                    child: widget.corner,
                  ),
                  _DigitKey('0', onPressed: _takesInput ? _addDigit : null),
                  SizedBox.square(
                    dimension: PinPad.keySize,
                    // A tooltip alone leaves the key without a name for
                    // screen readers on some platforms.
                    child: Semantics(
                      container: true,
                      label: l10n.appLockDeleteDigit,
                      button: true,
                      enabled: canDelete,
                      onTap: canDelete ? _deleteDigit : null,
                      excludeSemantics: true,
                      child: IconButton(
                        key: const ValueKey('pin-delete'),
                        tooltip: l10n.appLockDeleteDigit,
                        onPressed: canDelete ? _deleteDigit : null,
                        icon: const Icon(Icons.backspace_outlined),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          ?widget.footer,
        ],
      ),
    );
  }
}

/// The dots, which [shake] moves to each side.
class _PinDots extends StatelessWidget {
  const _PinDots({
    required this.length,
    required this.filled,
    required this.shake,
  });

  final int length;
  final int filled;
  final Animation<double> shake;

  /// How far the dots go to each side at first.
  static const _shakeDistance = 8.0;

  /// How often they go to each side before they come to rest.
  static const _shakeSwings = 3;

  /// Where the dots are [t] of the way through a shake: swinging to each
  /// side with less and less force.
  static double _shakeOffset(double t) =>
      _shakeDistance * math.sin(t * _shakeSwings * 2 * math.pi) * (1 - t);

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: shake,
      builder: (context, child) => Transform.translate(
        offset: Offset(_shakeOffset(shake.value), 0),
        child: child,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var index = 0; index < length; index++)
            _PinDot(isFilled: index < filled),
        ],
      ),
    );
  }
}

/// One dot, which fills as it grows to its full size.
class _PinDot extends StatefulWidget {
  const _PinDot({required this.isFilled});

  final bool isFilled;

  static const _size = 16.0;
  static const _growsFrom = 0.8;

  @override
  State<_PinDot> createState() => _PinDotState();
}

class _PinDotState extends State<_PinDot> with SingleTickerProviderStateMixin {
  late final AnimationController _fill = AnimationController(
    vsync: this,
    value: widget.isFilled ? 1 : 0,
  );
  late final CurvedAnimation _fillCurve = CurvedAnimation(
    parent: _fill,
    curve: Motion.enter,
    reverseCurve: Motion.exit.flipped,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _fill.duration = Motion.of(context).short2;
    if (Motion.of(context).isReduced && _fill.isAnimating) {
      _fill.value = widget.isFilled ? 1 : 0;
    }
  }

  @override
  void didUpdateWidget(_PinDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isFilled == oldWidget.isFilled) {
      return;
    }
    if (_fill.duration == Duration.zero) {
      _fill.value = widget.isFilled ? 1 : 0;
    } else if (widget.isFilled) {
      _fill.forward(from: 0);
    } else {
      _fill.reverse();
    }
  }

  @override
  void dispose() {
    _fillCurve.dispose();
    _fill.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: AnimatedBuilder(
        animation: _fillCurve,
        builder: (context, child) {
          final fill = _fillCurve.value;
          // Only a dot being filled grows; one being emptied keeps its size.
          final scale = _fill.status.isForwardOrCompleted
              ? _PinDot._growsFrom + (1 - _PinDot._growsFrom) * fill
              : 1.0;
          return Transform.scale(
            scale: scale,
            child: Container(
              width: _PinDot._size,
              height: _PinDot._size,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: colorScheme.primary.withValues(alpha: fill),
                border: Border.all(
                  color: Color.lerp(
                    colorScheme.outline,
                    colorScheme.primary,
                    fill,
                  )!,
                  width: 2,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _DigitKey extends StatelessWidget {
  const _DigitKey(this.digit, {required this.onPressed});

  final String digit;
  final void Function(String digit)? onPressed;

  @override
  Widget build(BuildContext context) {
    final onPressed = this.onPressed;
    return SizedBox.square(
      dimension: PinPad.keySize,
      child: FilledButton.tonal(
        key: ValueKey('pin-key-$digit'),
        style: FilledButton.styleFrom(
          shape: const CircleBorder(),
          padding: EdgeInsets.zero,
          textStyle: Theme.of(context).textTheme.headlineSmall,
        ),
        onPressed: onPressed == null ? null : () => onPressed(digit),
        child: Text(digit),
      ),
    );
  }
}

/// What a PIN screen has to say about the last entry, in the place it keeps
/// free between its title and the [PinPad].
class PinNotice extends StatelessWidget {
  const PinNotice(this.text, {super.key});

  /// Null keeps the place empty.
  final String? text;

  static const _width = 320.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = this.text;
    return ConstrainedBox(
      // PIN screens are scaled down to fit, so a notice left to be one long
      // line would shrink the keys with it.
      constraints: const BoxConstraints(minHeight: 56, maxWidth: _width),
      child: Center(
        child: text == null
            ? null
            : Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    text,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
