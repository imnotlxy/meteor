import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// Gives a control that looks smaller than a finger the touch area of one:
/// it takes up [minSize], and a press anywhere in there that misses [child]
/// is handed to it, while [child] keeps its own size and state layers. Screen
/// readers find it by that same area: the semantics of [child] become one
/// node of this size, which still has their label, role and actions.
///
/// This is what Material buttons do with a padded tap target size, except
/// that they shrink it along with their visual density, so a compact button
/// ends up at 40.
class MinTapTarget extends SingleChildRenderObjectWidget {
  final Size minSize;
  final AlignmentGeometry alignment;

  const MinTapTarget({
    super.key,
    this.minSize = const Size.square(kMinInteractiveDimension),
    this.alignment = Alignment.center,
    required Widget super.child,
  });

  @override
  RenderObject createRenderObject(BuildContext context) => RenderMinTapTarget(
    minSize,
    alignment: alignment,
    textDirection: Directionality.maybeOf(context),
  );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderMinTapTarget renderObject,
  ) {
    renderObject
      ..minSize = minSize
      ..alignment = alignment
      ..textDirection = Directionality.maybeOf(context);
  }
}

/// Lays out and hit tests a [MinTapTarget].
class RenderMinTapTarget extends RenderAligningShiftedBox {
  RenderMinTapTarget(
    this._minSize, {
    required super.alignment,
    required super.textDirection,
  });

  Size _minSize;

  set minSize(Size value) {
    if (_minSize != value) {
      _minSize = value;
      markNeedsLayout();
    }
  }

  Size _grown(Size childSize) => Size(
    math.max(childSize.width, _minSize.width),
    math.max(childSize.height, _minSize.height),
  );

  @override
  double computeMinIntrinsicWidth(double height) =>
      math.max(super.computeMinIntrinsicWidth(height), _minSize.width);

  @override
  double computeMaxIntrinsicWidth(double height) =>
      math.max(super.computeMaxIntrinsicWidth(height), _minSize.width);

  @override
  double computeMinIntrinsicHeight(double width) =>
      math.max(super.computeMinIntrinsicHeight(width), _minSize.height);

  @override
  double computeMaxIntrinsicHeight(double width) =>
      math.max(super.computeMaxIntrinsicHeight(width), _minSize.height);

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.constrain(
    _grown(child?.getDryLayout(constraints.loosen()) ?? Size.zero),
  );

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.constrain(_minSize);
      return;
    }
    child.layout(constraints.loosen(), parentUsesSize: true);
    size = constraints.constrain(_grown(child.size));
    alignChild();
  }

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    config
      ..isSemanticBoundary = true
      ..isMergingSemanticsOfDescendants = true;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!size.contains(position)) {
      return false;
    }
    if (super.hitTest(result, position: position)) {
      return true;
    }
    final child = this.child;
    if (child == null) {
      return false;
    }
    final center = child.size.center(Offset.zero);
    return result.addWithRawTransform(
      transform: MatrixUtils.forceToPoint(center),
      position: center,
      hitTest: (result, position) => child.hitTest(result, position: center),
    );
  }
}
