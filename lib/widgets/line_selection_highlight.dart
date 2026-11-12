/// The highlight of text selected inside a [SelectionArea], drawn line by
/// line.
///
/// A paragraph draws its own highlight around each run of glyphs, so that in
/// a line mixing scripts the boxes of the two fonts differ in height, and the
/// boxes of two lines overlap or leave a gap wherever the line height is not
/// that of the glyphs. Text fields highlight whole lines already.
library;

import 'dart:ui' as ui show BoxHeightStyle;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Highlights the selection in [child], a [Text], as whole lines that meet
/// exactly, in place of the paragraph's own highlight.
class LineSelectionHighlight extends StatelessWidget {
  const LineSelectionHighlight({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (SelectionContainer.maybeOf(context) == null) {
      return child;
    }
    final color =
        DefaultSelectionStyle.of(context).selectionColor ??
        DefaultSelectionStyle.defaultColor;
    return _LineSelectionPaint(
      color: color,
      child: DefaultSelectionStyle.merge(
        selectionColor: color.withValues(alpha: 0),
        child: child,
      ),
    );
  }
}

/// The parts of the lines of [paragraph] that its selection covers, in the
/// paragraph's coordinates: one rectangle for each stretch of a line, from
/// the bottom of the line above to the bottom of its own.
List<Rect> selectedLineRects(RenderParagraph paragraph) {
  // The paragraph offers its selection to tests only, and nothing else tells
  // which of its text is selected.
  // ignore: invalid_use_of_visible_for_testing_member
  final selections = paragraph.selections
      .where((selection) => selection.isValid && !selection.isCollapsed)
      .toList();
  if (selections.isEmpty) {
    return const [];
  }

  List<TextBox> lineBoxes(TextSelection selection) => paragraph
      .getBoxesForSelection(selection, boxHeightStyle: ui.BoxHeightStyle.max);

  // A box as high as its line still starts below the line's top by what the
  // line height was rounded up by, so the top is taken from the line above.
  var lastSelected = 0;
  for (final selection in selections) {
    if (selection.end > lastSelected) {
      lastSelected = selection.end;
    }
  }
  final lineBottoms = {
    for (final box in lineBoxes(
      TextSelection(baseOffset: 0, extentOffset: lastSelected),
    ))
      box.bottom,
  }.toList()..sort();
  final lineTops = <double, double>{
    for (var line = 0; line < lineBottoms.length; line++)
      lineBottoms[line]: line == 0 ? 0 : lineBottoms[line - 1],
  };

  final stretchesByLine = <double, List<(double, double)>>{};
  for (final selection in selections) {
    for (final box in lineBoxes(selection)) {
      if (box.left < box.right) {
        (stretchesByLine[box.bottom] ??= []).add((box.left, box.right));
      }
    }
  }

  final rects = <Rect>[];
  for (final bottom in stretchesByLine.keys.toList()..sort()) {
    final top = lineTops[bottom] ?? 0;
    final stretches = stretchesByLine[bottom]!
      ..sort((a, b) => a.$1.compareTo(b.$1));
    var (left, right) = stretches.first;
    for (final (nextLeft, nextRight) in stretches.skip(1)) {
      if (nextLeft <= right) {
        if (nextRight > right) {
          right = nextRight;
        }
      } else {
        rects.add(Rect.fromLTRB(left, top, right, bottom));
        (left, right) = (nextLeft, nextRight);
      }
    }
    rects.add(Rect.fromLTRB(left, top, right, bottom));
  }
  return rects;
}

class _LineSelectionPaint extends SingleChildRenderObjectWidget {
  const _LineSelectionPaint({required this.color, required super.child});

  final Color color;

  @override
  RenderLineSelectionHighlight createRenderObject(BuildContext context) =>
      RenderLineSelectionHighlight(color: color);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderLineSelectionHighlight renderObject,
  ) {
    renderObject.color = color;
  }
}

/// Paints the selected lines of the paragraph below it, behind that
/// paragraph. A change of selection repaints the paragraph, and this with it,
/// as long as no repaint boundary comes between the two.
class RenderLineSelectionHighlight extends RenderProxyBox {
  RenderLineSelectionHighlight({required this._color});

  Color get color => _color;
  Color _color;
  set color(Color value) {
    if (value == _color) return;
    _color = value;
    markNeedsPaint();
  }

  /// The paragraph whose selection this paints, if it has been laid out.
  RenderParagraph? get paragraph {
    RenderObject? node = child;
    while (node != null && node is! RenderParagraph) {
      node = node is RenderObjectWithChildMixin ? node.child : null;
    }
    return node as RenderParagraph?;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final paragraph = this.paragraph;
    final rects = paragraph == null
        ? const <Rect>[]
        : selectedLineRects(paragraph);
    if (rects.isNotEmpty) {
      // One path, so that lines meeting between two pixels leave no seam.
      final lines = Path();
      for (final rect in rects) {
        lines.addRect(rect);
      }
      final canvas = context.canvas;
      canvas.save();
      canvas.translate(offset.dx, offset.dy);
      canvas.transform(paragraph!.getTransformTo(this).storage);
      canvas.drawPath(lines, Paint()..color = _color);
      canvas.restore();
    }
    super.paint(context, offset);
  }
}
