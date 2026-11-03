import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';

/// A newly generated recovery key, masked like a spoiler until the user
/// reveals it, so it is not exposed to onlookers or screen recordings by
/// default.
///
/// While hidden the key is not in the widget tree at all: a placeholder of
/// the same shape keeps the layout stable, and nothing reaches screen readers
/// or text selection. Every new instance starts hidden.
class RecoveryKeyReveal extends StatefulWidget {
  final String recoveryKey;

  const RecoveryKeyReveal({super.key, required this.recoveryKey});

  @override
  State<RecoveryKeyReveal> createState() => _RecoveryKeyRevealState();
}

class _RecoveryKeyRevealState extends State<RecoveryKeyReveal> {
  bool _revealed = false;

  void _toggle() => setState(() => _revealed = !_revealed);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final style = theme.textTheme.bodyLarge;
    final l10n = context.l10n;

    return Row(
      children: [
        Expanded(
          child: _revealed
              ? SelectableText(widget.recoveryKey, style: style)
              : _MaskedKey(
                  placeholder: _placeholderFor(widget.recoveryKey),
                  style: style,
                  color: colorScheme.onSurfaceVariant,
                  onTap: _toggle,
                ),
        ),
        const SizedBox(width: 8),
        IconButton(
          onPressed: _toggle,
          tooltip: _revealed
              ? l10n.encryptionHideRecoveryKey
              : l10n.encryptionShowRecoveryKey,
          icon: Icon(
            _revealed
                ? Icons.visibility_off_outlined
                : Icons.visibility_outlined,
          ),
        ),
      ],
    );
  }

  static String _placeholderFor(String recoveryKey) =>
      recoveryKey.replaceAll(RegExp(r'\S'), 'x');
}

/// The speckled cover of the hidden key. The toggle button next to it is the
/// accessible control, so this tap target stays out of semantics and focus.
class _MaskedKey extends StatelessWidget {
  final String placeholder;
  final TextStyle? style;
  final Color color;
  final VoidCallback onTap;

  const _MaskedKey({
    required this.placeholder,
    required this.style,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final textStyle = (style ?? const TextStyle()).copyWith(
      color: Colors.transparent,
    );
    return ExcludeSemantics(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: CustomPaint(
            foregroundPainter: _SpeckleMaskPainter(
              text: TextSpan(text: placeholder, style: textStyle),
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context),
              color: color,
            ),
            child: Text(placeholder, style: textStyle),
          ),
        ),
      ),
    );
  }
}

/// Paints the same speckled line-box mask as hidden spoiler text in messages.
class _SpeckleMaskPainter extends CustomPainter {
  final TextSpan text;
  final TextDirection textDirection;
  final TextScaler textScaler;
  final Color color;

  const _SpeckleMaskPainter({
    required this.text,
    required this.textDirection,
    required this.textScaler,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final length = text.toPlainText().length;
    final layout = TextPainter(
      text: text,
      textDirection: textDirection,
      textScaler: textScaler,
    )..layout(maxWidth: size.width);
    final boxes = layout.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: length),
    );
    layout.dispose();
    final fill = Paint()..color = color.withValues(alpha: 0.32);
    final speckle = Paint()..color = color.withValues(alpha: 0.7);
    final random = math.Random(length);
    for (final box in boxes) {
      final rect = box.toRect().inflate(1);
      if (rect.width <= 0 || rect.height <= 0) continue;
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(4)),
        fill,
      );
      final speckles = (rect.width * rect.height / 18).ceil();
      for (var i = 0; i < speckles; i++) {
        canvas.drawCircle(
          Offset(
            rect.left + 2 + random.nextDouble() * math.max(0, rect.width - 4),
            rect.top + 2 + random.nextDouble() * math.max(0, rect.height - 4),
          ),
          0.6 + random.nextDouble() * 0.7,
          speckle,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SpeckleMaskPainter oldDelegate) =>
      oldDelegate.text != text ||
      oldDelegate.textDirection != textDirection ||
      oldDelegate.textScaler != textScaler ||
      oldDelegate.color != color;
}
