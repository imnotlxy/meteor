import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';

/// Takes a PIN of [length] digits from its own keys or the keyboard, showing
/// only how many are in. [onCompleted] gets the PIN once it is whole; the pad
/// takes nothing while that runs and starts empty again after it.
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
  final Future<void> Function(String pin) onCompleted;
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

class _PinPadState extends State<PinPad> {
  final _focusNode = FocusNode(debugLabel: 'PinPad');
  String _digits = '';
  bool _isSubmitting = false;

  bool get _takesInput => widget.enabled && !_isSubmitting;

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _addDigit(String digit) async {
    if (!_takesInput || _digits.length >= widget.length) {
      return;
    }
    setState(() => _digits += digit);
    if (_digits.length < widget.length) {
      return;
    }
    setState(() => _isSubmitting = true);
    try {
      await widget.onCompleted(_digits);
    } finally {
      if (mounted) {
        setState(() {
          _digits = '';
          _isSubmitting = false;
        });
      }
    }
  }

  void _deleteDigit() {
    if (!_takesInput || _digits.isEmpty) {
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
            child: _PinDots(length: widget.length, filled: _digits.length),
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

class _PinDots extends StatelessWidget {
  const _PinDots({required this.length, required this.filled});

  final int length;
  final int filled;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var index = 0; index < length; index++)
          Container(
            width: 16,
            height: 16,
            margin: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: index < filled ? colorScheme.primary : null,
              border: Border.all(
                color: index < filled
                    ? colorScheme.primary
                    : colorScheme.outline,
                width: 2,
              ),
            ),
          ),
      ],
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
