import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';

/// Centers a page's content and caps its width at [kMaxContentWidth], so that
/// forms and lists on secondary pages do not stretch across a wide window or
/// detail pane.
///
/// A scroll view takes [ContentWidthPadding] instead, so that it still spans
/// the page and scrolls from anywhere on it.
class ContentWidth extends StatelessWidget {
  const ContentWidth({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: kMaxContentWidth),
        child: SizedBox(width: double.infinity, child: child),
      ),
    );
  }
}

/// Builds a scroll view whose [padding] grows on both sides as far as needed
/// to keep its content within [kMaxContentWidth] and centered.
class ContentWidthPadding extends StatelessWidget {
  const ContentWidthPadding({
    required this.padding,
    required this.builder,
    super.key,
  });

  /// The view's padding in a window narrow enough not to need more.
  final EdgeInsets padding;
  final Widget Function(BuildContext context, EdgeInsets padding) builder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final extra = max(
          0.0,
          (constraints.maxWidth - padding.horizontal - kMaxContentWidth) / 2,
        );
        return builder(
          context,
          padding.copyWith(
            left: padding.left + extra,
            right: padding.right + extra,
          ),
        );
      },
    );
  }
}
