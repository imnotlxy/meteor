/// Inline code backgrounds painted behind laid-out text, one rounded rect per
/// line, instead of `TextStyle.backgroundColor`: the engine paints that per
/// font run with the run's own ascent and descent, so where monospace,
/// CJK fallback and emoji fonts meet the background steps and leaves seams.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Shape and layout of an inline code background.
abstract final class InlineCodeBackground {
  static const double horizontalPadding = 3;
  static const Radius radius = Radius.circular(6);

  /// Paints [lines], from [lineRectsOf], shifted by [offset]. Text smaller
  /// than its surroundings, such as a superscript, gives its [scale] so
  /// that its background keeps the same shape.
  static void paint(
    Canvas canvas,
    Iterable<Rect> lines,
    Paint paint, {
    Offset offset = Offset.zero,
    double scale = 1,
  }) {
    final padding = horizontalPadding * scale;
    for (final line in lines) {
      final rect = Rect.fromLTRB(
        line.left - padding,
        line.top,
        line.right + padding,
        line.bottom,
      ).shift(offset);
      canvas.drawRRect(RRect.fromRectAndRadius(rect, radius * scale), paint);
    }
  }

  /// The rects to paint for the code at [range] of laid-out [text]: one per
  /// line, as tall as the tallest of its boxes, without the white space
  /// the code wraps at, which the line break leaves blank.
  static List<Rect> lineRectsOf({
    required String text,
    required TextRange range,
    required List<TextBox> Function(TextSelection selection) boxesFor,
    required TextPosition Function(Offset offset) positionAt,
  }) {
    final lines = lineRects(
      boxesFor(TextSelection(baseOffset: range.start, extentOffset: range.end)),
    )..sort((a, b) => a.top.compareTo(b.top));
    for (var i = 0; i < lines.length - 1; i++) {
      final next = lines[i + 1];
      final wrapAt = positionAt(Offset(next.left + 0.5, next.center.dy)).offset
          .clamp(range.start, range.end);
      var spaceStart = wrapAt;
      while (spaceStart > range.start &&
          _isSpace(text.codeUnitAt(spaceStart - 1))) {
        spaceStart--;
      }
      if (spaceStart == wrapAt) {
        continue;
      }
      final line = lines[i];
      for (final space in lineRects(
        boxesFor(TextSelection(baseOffset: spaceStart, extentOffset: wrapAt)),
      )) {
        if (space.center.dy < line.top || space.center.dy > line.bottom) {
          continue;
        }
        if (space.right >= line.right - 0.5) {
          lines[i] = Rect.fromLTRB(
            line.left,
            line.top,
            math.max(line.left, space.left),
            line.bottom,
          );
        } else if (space.left <= line.left + 0.5) {
          lines[i] = Rect.fromLTRB(
            math.min(line.right, space.right),
            line.top,
            line.right,
            line.bottom,
          );
        }
      }
    }
    return [
      for (final line in lines)
        if (!line.isEmpty) line,
    ];
  }

  static bool _isSpace(int codeUnit) =>
      codeUnit == 0x20 ||
      codeUnit == 0x09 ||
      codeUnit == 0x0A ||
      codeUnit == 0x3000;

  /// Merges [boxes] that share a line, which is where they overlap
  /// vertically, into the rect that bounds them.
  static List<Rect> lineRects(Iterable<TextBox> boxes) {
    final lines = <Rect>[];
    for (final box in boxes) {
      final rect = box.toRect();
      if (rect.isEmpty) {
        continue;
      }
      final center = rect.center.dy;
      final index = lines.indexWhere(
        (line) =>
            (center >= line.top && center <= line.bottom) ||
            (line.center.dy >= rect.top && line.center.dy <= rect.bottom),
      );
      if (index < 0) {
        lines.add(rect);
      } else {
        lines[index] = lines[index].expandToInclude(rect);
      }
    }
    return lines;
  }
}

/// Paints the inline code backgrounds of the paragraph below it, given as
/// [ranges] of its text, behind the text.
class InlineCodeParagraphBackdrop extends SingleChildRenderObjectWidget {
  final List<TextRange> ranges;
  final Color color;

  /// See [InlineCodeBackground.paint].
  final double scale;

  const InlineCodeParagraphBackdrop({
    super.key,
    required this.ranges,
    required this.color,
    this.scale = 1,
    required super.child,
  });

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderInlineCodeParagraphBackdrop(ranges, color, scale);

  @override
  void updateRenderObject(
    BuildContext context,
    RenderInlineCodeParagraphBackdrop renderObject,
  ) {
    renderObject
      ..ranges = ranges
      ..color = color
      ..scale = scale;
  }
}

/// The render object of [InlineCodeParagraphBackdrop].
class RenderInlineCodeParagraphBackdrop extends RenderProxyBox {
  RenderInlineCodeParagraphBackdrop(this._ranges, this._color, this._scale);

  List<TextRange> _ranges;
  set ranges(List<TextRange> value) {
    if (listEquals(value, _ranges)) return;
    _ranges = value;
    markNeedsPaint();
  }

  Color _color;
  set color(Color value) {
    if (value == _color) return;
    _color = value;
    markNeedsPaint();
  }

  double _scale;
  set scale(double value) {
    if (value == _scale) return;
    _scale = value;
    markNeedsPaint();
  }

  RenderParagraph? _findParagraph(RenderObject root) {
    if (root is RenderParagraph) {
      return root;
    }
    RenderParagraph? found;
    root.visitChildren((child) {
      found ??= _findParagraph(child);
    });
    return found;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final paragraph = child == null ? null : _findParagraph(child!);
    if (paragraph != null && paragraph.hasSize) {
      final text = paragraph.text.toPlainText(includeSemanticsLabels: false);
      final origin =
          offset + paragraph.localToGlobal(Offset.zero, ancestor: this);
      final paint = Paint()..color = _color;
      for (final range in _ranges) {
        if (range.end > text.length) {
          continue;
        }
        InlineCodeBackground.paint(
          context.canvas,
          InlineCodeBackground.lineRectsOf(
            text: text,
            range: range,
            boxesFor: paragraph.getBoxesForSelection,
            positionAt: paragraph.getPositionForOffset,
          ),
          paint,
          offset: origin,
          scale: _scale,
        );
      }
    }
    super.paint(context, offset);
  }
}

/// Paints the inline code backgrounds of the [EditableText] below it, given
/// as [ranges] of its text, behind the text, selection and caret.
///
/// A [TextField] keeps its text inside a repaint boundary, so this repaints
/// itself when [repaint] notifies or the field scrolls.
class InlineCodeBackdrop extends StatefulWidget {
  final List<TextRange> Function() ranges;
  final Color color;
  final Listenable repaint;
  final Widget child;

  const InlineCodeBackdrop({
    super.key,
    required this.ranges,
    required this.color,
    required this.repaint,
    required this.child,
  });

  @override
  State<InlineCodeBackdrop> createState() => _InlineCodeBackdropState();
}

class _InlineCodeBackdropState extends State<InlineCodeBackdrop> {
  final _ScrollNotifier _scrolled = _ScrollNotifier();

  @override
  void dispose() {
    _scrolled.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollUpdateNotification>(
      onNotification: (_) {
        _scrolled.scrolled();
        return false;
      },
      child: _InlineCodeBackdropPaint(
        ranges: widget.ranges,
        color: widget.color,
        repaint: Listenable.merge([widget.repaint, _scrolled]),
        child: widget.child,
      ),
    );
  }
}

class _ScrollNotifier extends ChangeNotifier {
  void scrolled() => notifyListeners();
}

class _InlineCodeBackdropPaint extends SingleChildRenderObjectWidget {
  final List<TextRange> Function() ranges;
  final Color color;
  final Listenable repaint;

  const _InlineCodeBackdropPaint({
    required this.ranges,
    required this.color,
    required this.repaint,
    required super.child,
  });

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderInlineCodeBackdrop(ranges, color, repaint);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderInlineCodeBackdrop renderObject,
  ) {
    renderObject
      ..ranges = ranges
      ..color = color
      ..repaint = repaint;
  }
}

class _RenderInlineCodeBackdrop extends RenderProxyBox {
  _RenderInlineCodeBackdrop(this.ranges, this._color, this._repaint);

  List<TextRange> Function() ranges;

  Color _color;
  set color(Color value) {
    if (value == _color) return;
    _color = value;
    markNeedsPaint();
  }

  Listenable _repaint;
  set repaint(Listenable value) {
    if (identical(value, _repaint)) return;
    if (attached) {
      _repaint.removeListener(markNeedsPaint);
      value.addListener(markNeedsPaint);
    }
    _repaint = value;
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _repaint.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    _repaint.removeListener(markNeedsPaint);
    super.detach();
  }

  RenderEditable? _findEditable(RenderObject root) {
    if (root is RenderEditable) {
      return root;
    }
    RenderEditable? found;
    root.visitChildren((child) {
      found ??= _findEditable(child);
    });
    return found;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final codeRanges = ranges();
    final editable = child == null || codeRanges.isEmpty
        ? null
        : _findEditable(child!);
    if (editable != null && editable.hasSize && editable.attached) {
      _paintBackgrounds(context.canvas, offset, editable, codeRanges);
    }
    super.paint(context, offset);
  }

  void _paintBackgrounds(
    Canvas canvas,
    Offset offset,
    RenderEditable editable,
    List<TextRange> codeRanges,
  ) {
    final transform = editable.getTransformTo(this);
    final paint = Paint()..color = _color;
    canvas
      ..save()
      ..translate(offset.dx, offset.dy)
      ..transform(transform.storage)
      ..clipRect(
        Rect.fromLTRB(
          -InlineCodeBackground.horizontalPadding,
          0,
          editable.size.width + InlineCodeBackground.horizontalPadding,
          editable.size.height,
        ),
      );
    final text = editable.plainText;
    for (final range in codeRanges) {
      if (range.end > text.length) {
        continue;
      }
      InlineCodeBackground.paint(
        canvas,
        InlineCodeBackground.lineRectsOf(
          text: text,
          range: range,
          boxesFor: editable.getBoxesForSelection,
          positionAt: (offset) =>
              editable.getPositionForPoint(editable.localToGlobal(offset)),
        ),
        paint,
      );
    }
    canvas.restore();
  }
}
