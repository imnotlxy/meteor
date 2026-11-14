import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// The color the render tree below [root] paints at [position], given in
/// [root]'s coordinates, as it was laid out and painted in the last frame;
/// null where it paints no surface there.
///
/// An estimate for a subtree that is not on screen, such as the app behind
/// the lock screen, whose pixels cannot be read back: surfaces are what
/// Material and [DecoratedBox] paint, moved by the transforms and faded by
/// the opacity in the render tree. Content, [ColoredBox]es, pictures and
/// painters that transform or fade what they paint themselves are not seen,
/// so what is on screen is read from the frame instead (see
/// `LinuxHeaderBarSync`).
Color? surfaceColorAt(RenderObject root, Offset position) {
  final color = _compose(root, position, Colors.transparent);
  return color.a == 0 ? null : color;
}

Color _compose(RenderObject node, Offset position, Color below) {
  if (node is RenderBox &&
      (!node.hasSize || !(Offset.zero & node.size).contains(position))) {
    return below;
  }

  final opacity = switch (node) {
    RenderOpacity(:final opacity) => opacity,
    RenderAnimatedOpacityMixin(:final opacity) => opacity.value,
    _ => 1.0,
  };
  if (opacity == 0) {
    return below;
  }

  // A faded subtree is drawn on its own and then faded as a whole, so what
  // it paints on top of itself is settled before it meets what is below.
  var color = opacity < 1 ? Colors.transparent : below;
  final fill = _fillOf(node);
  if (fill != null) {
    color = Color.alphaBlend(fill, color);
  }
  node.visitChildren((child) {
    if (!node.paintsChild(child)) {
      return;
    }
    final childPosition = _toChild(node, child, position);
    if (childPosition != null) {
      color = _compose(child, childPosition, color);
    }
  });
  if (node is RenderDecoratedBox &&
      node.position == DecorationPosition.foreground) {
    final foreground = _colorOf(node.decoration);
    if (foreground != null) {
      color = Color.alphaBlend(foreground, color);
    }
  }

  if (opacity < 1) {
    return Color.alphaBlend(color.withValues(alpha: color.a * opacity), below);
  }
  return color;
}

Color? _fillOf(RenderObject node) => switch (node) {
  RenderPhysicalShape(:final color) => color,
  RenderPhysicalModel(:final color) => color,
  RenderDecoratedBox(
    :final decoration,
    position: DecorationPosition.background,
  ) =>
    _colorOf(decoration),
  _ => null,
};

Color? _colorOf(Decoration decoration) => switch (decoration) {
  BoxDecoration(:final color) => color,
  ShapeDecoration(:final color) => color,
  _ => null,
};

Offset? _toChild(RenderObject parent, RenderObject child, Offset position) {
  final transform = Matrix4.identity();
  parent.applyPaintTransform(child, transform);
  final translation = MatrixUtils.getAsTranslation(transform);
  if (translation != null) {
    return position - translation;
  }
  final inverse = Matrix4.tryInvert(transform);
  return inverse == null ? null : MatrixUtils.transformPoint(inverse, position);
}
