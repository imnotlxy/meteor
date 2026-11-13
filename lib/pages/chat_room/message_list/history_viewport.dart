/// The viewport of the chat history, which lays out rows from the newest
/// at the bottom upwards and keeps a row in place while others change height.
library;

import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

/// Where in the viewport, as a fraction of its height from the top, the row
/// lies that stays in place when rows around it change height.
const double historyAnchorFromTop = 0.35;

class HistoryViewport extends MultiChildRenderObjectWidget {
  final ViewportOffset offset;
  final HistoryGeometry geometry;
  final double cacheExtent;
  final bool followsNewest;

  const HistoryViewport({
    super.key,
    required this.offset,
    required this.geometry,
    required this.cacheExtent,
    required this.followsNewest,
    required super.children,
  });

  @override
  RenderObject createRenderObject(BuildContext context) {
    return RenderHistoryViewport(
      offset: offset,
      geometry: geometry,
      cacheExtent: cacheExtent,
      followsNewest: followsNewest,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    RenderHistoryViewport renderObject,
  ) {
    renderObject
      ..offset = offset
      ..geometryIndex = geometry
      ..cacheExtent = cacheExtent
      ..followsNewest = followsNewest;
  }
}

class HistoryViewportItem extends ParentDataWidget<_HistoryViewportParentData> {
  final int index;

  /// Set while the row animates its height, which makes it a poor anchor for
  /// keeping the rows around it in place.
  final bool isResizing;

  const HistoryViewportItem({
    super.key,
    required this.index,
    this.isResizing = false,
    required super.child,
  });

  @override
  void applyParentData(RenderObject renderObject) {
    final parentData = renderObject.parentData! as _HistoryViewportParentData;
    parentData.isResizing = isResizing;
    if (parentData.index == index) {
      return;
    }

    parentData.index = index;
    final parent = renderObject.parent;
    if (parent is RenderObject) {
      parent.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => HistoryViewport;

  /// Keeps the top of the row holding [context] in place on the next layout,
  /// so that a height change the user caused there, such as expanding a
  /// `<details>`, only moves the rows below it. While the newest message is
  /// shown the list stays at the bottom instead.
  static void keepInPlace(BuildContext context) {
    final viewport = context
        .findAncestorRenderObjectOfType<RenderHistoryViewport>();
    if (viewport == null) {
      return;
    }
    var row = context.findRenderObject();
    while (row != null && row.parent != viewport) {
      row = row.parent;
    }
    if (row is RenderBox) {
      viewport.keepInPlace(row);
    }
  }
}

class _HistoryViewportParentData extends ContainerBoxParentData<RenderBox> {
  int index = 0;
  bool isResizing = false;
}

class _HistoryLayoutAnchor {
  final RenderBox child;
  final double offset;

  const _HistoryLayoutAnchor({required this.child, required this.offset});
}

class RenderHistoryViewport extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _HistoryViewportParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _HistoryViewportParentData> {
  ViewportOffset _offset;
  HistoryGeometry _geometry;
  double _cacheExtent;
  double _scrollMin = 0;
  double _scrollMax = 0;
  double? _lastPaintScrollPixels;
  RenderBox? _keptInPlace;

  /// While the newest message is shown, a live list keeps showing the newest
  /// as messages arrive. A focused list that paginates forwards keeps the
  /// shown messages in place instead, or loading the next page would skip
  /// the user past it.
  bool followsNewest;

  RenderHistoryViewport({
    required this._offset,
    required this._geometry,
    required this._cacheExtent,
    required this.followsNewest,
  });

  set offset(ViewportOffset value) {
    if (_offset == value) {
      return;
    }

    _offset.removeListener(_handleOffsetChanged);
    _offset = value;
    _offset.addListener(_handleOffsetChanged);
    _lastPaintScrollPixels = null;
    markNeedsPaint();
  }

  set geometryIndex(HistoryGeometry value) {
    if (_geometry == value) {
      return;
    }

    if (attached) {
      _geometry.removeListener(_handleGeometryChanged);
    }
    _geometry = value;
    if (attached) {
      _geometry.addListener(_handleGeometryChanged);
    }
    _lastPaintScrollPixels = null;
    markNeedsLayout();
  }

  set cacheExtent(double value) {
    if (_cacheExtent == value) {
      return;
    }

    _cacheExtent = value;
    _lastPaintScrollPixels = null;
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _offset.addListener(_handleOffsetChanged);
    _geometry.addListener(_handleGeometryChanged);
  }

  @override
  void detach() {
    _offset.removeListener(_handleOffsetChanged);
    _geometry.removeListener(_handleGeometryChanged);
    super.detach();
  }

  void keepInPlace(RenderBox child) {
    _keptInPlace = child;
    markNeedsLayout();
  }

  /// The scroll offset shown at [y] below the top edge of the viewport.
  double scrollOffsetAt(double y) => size.height - y + _paintScrollPixels();

  /// Keeps the row at viewport [index] in place on the next layout like
  /// [keepInPlace], provided any of it is on screen.
  void keepVisibleRowInPlace(int index) {
    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      if (parentData.index == index) {
        final top = parentData.offset.dy + _paintScrollPixels();
        if (child.hasSize && top < size.height && top + child.size.height > 0) {
          keepInPlace(child);
        }
        return;
      }
      child = parentData.nextSibling;
    }
  }

  void _handleOffsetChanged() {
    final paintScrollPixels = _paintScrollPixels();
    final lastPaintScrollPixels = _lastPaintScrollPixels;
    if (lastPaintScrollPixels != null &&
        (lastPaintScrollPixels - paintScrollPixels).abs() <= 0.01) {
      return;
    }

    _lastPaintScrollPixels = paintScrollPixels;
    markNeedsPaint();
  }

  void _handleGeometryChanged() {
    _lastPaintScrollPixels = null;
    markNeedsLayout();
  }

  @override
  bool get sizedByParent => true;

  @override
  bool get isRepaintBoundary => true;

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! _HistoryViewportParentData) {
      child.parentData = _HistoryViewportParentData();
    }
  }

  @override
  void performResize() {
    size = constraints.biggest;
    if (!size.isFinite) {
      size = constraints.constrain(const Size(0, 0));
    }
  }

  @override
  void performLayout() {
    _offset.applyViewportDimension(size.height);
    final appliedCorrection = _geometry.pendingLayoutCorrection;
    _geometry.pendingLayoutCorrection = 0;
    final anchor = _captureLayoutAnchor(appliedCorrection);

    final childConstraints = BoxConstraints(
      minWidth: size.width,
      maxWidth: size.width,
      minHeight: 0,
      maxHeight: double.infinity,
    );

    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      child.layout(childConstraints, parentUsesSize: true);
      _geometry.recordMeasuredExtent(
        parentData.index,
        child.size.height,
        notify: false,
      );
      final itemEndOffset = _geometry.offsetOf(parentData.index + 1);
      final childOffset = Offset(0, size.height - itemEndOffset);
      if (parentData.offset != childOffset) {
        parentData.offset = childOffset;
      }
      child = parentData.nextSibling;
    }

    _updateScrollBounds();
    _restoreLayoutAnchor(anchor, appliedCorrection);
    _offset.applyContentDimensions(_scrollMin, _scrollMax);
    _lastPaintScrollPixels = _paintScrollPixels();
    _requestWindowRefreshIfNeeded();
  }

  /// [appliedCorrection] has moved the offset since the children were last
  /// laid out.
  _HistoryLayoutAnchor? _captureLayoutAnchor(double appliedCorrection) {
    final keptInPlace = _keptInPlace;
    _keptInPlace = null;
    // Where the user left the list, before rows that changed their estimated
    // heights moved the offset, as when the room narrows or widens.
    if (!_offset.hasPixels ||
        (followsNewest &&
            _offset.pixels - appliedCorrection <= _scrollMin + 0.5)) {
      return null;
    }
    if (keptInPlace != null &&
        keptInPlace.parent == this &&
        keptInPlace.hasSize) {
      final parentData = keptInPlace.parentData! as _HistoryViewportParentData;
      return _HistoryLayoutAnchor(
        child: keptInPlace,
        offset: parentData.offset.dy,
      );
    }

    RenderBox? bestChild;
    double? bestOffset;
    var bestDistance = double.infinity;
    final viewportAnchorY = size.height * historyAnchorFromTop;

    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      if (!child.hasSize || parentData.isResizing) {
        child = parentData.nextSibling;
        continue;
      }

      final childTop =
          parentData.offset.dy + _offset.pixels - appliedCorrection;
      final childBottom = childTop + child.size.height;
      final distance =
          childTop <= viewportAnchorY && childBottom >= viewportAnchorY
          ? 0.0
          : math.min(
              (childTop - viewportAnchorY).abs(),
              (childBottom - viewportAnchorY).abs(),
            );
      if (distance < bestDistance) {
        bestChild = child;
        bestOffset = parentData.offset.dy;
        bestDistance = distance;
      }
      child = parentData.nextSibling;
    }

    if (bestChild == null || bestOffset == null) {
      return null;
    }

    return _HistoryLayoutAnchor(child: bestChild, offset: bestOffset);
  }

  void _restoreLayoutAnchor(
    _HistoryLayoutAnchor? anchor,
    double appliedCorrection,
  ) {
    if (anchor == null || anchor.child.parent != this || !_offset.hasPixels) {
      return;
    }

    final parentData = anchor.child.parentData! as _HistoryViewportParentData;
    final correction = anchor.offset - parentData.offset.dy - appliedCorrection;
    if (correction.abs() <= 0.5) {
      return;
    }

    final targetPixels = (_offset.pixels + correction)
        .clamp(_scrollMin, _scrollMax)
        .toDouble();
    final clampedCorrection = targetPixels - _offset.pixels;
    if (clampedCorrection.abs() > 0.5) {
      _offset.correctBy(clampedCorrection);
    }
  }

  void _updateScrollBounds() {
    final fullMax = (_geometry.estimatedTotalExtent - size.height).clamp(
      0.0,
      double.infinity,
    );
    _scrollMin = 0;
    _scrollMax = fullMax.toDouble();
  }

  void _requestWindowRefreshIfNeeded() {
    final first = firstChild;
    final last = lastChild;
    if (first == null || last == null) {
      return;
    }

    final firstParentData = first.parentData! as _HistoryViewportParentData;
    final lastParentData = last.parentData! as _HistoryViewportParentData;
    final scrollPixels = _effectiveScrollPixels();
    final desiredStart = (scrollPixels - _cacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final desiredEnd = (scrollPixels + size.height + _cacheExtent).clamp(
      0.0,
      _geometry.estimatedTotalExtent,
    );
    final mountedStart = _geometry.offsetOf(firstParentData.index);
    final mountedEnd = _geometry.offsetOf(lastParentData.index + 1);
    const tolerance = 24.0;

    if (mountedStart > desiredStart + tolerance ||
        mountedEnd < desiredEnd - tolerance) {
      _geometry.requestWindowRefresh();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      (context, offset) => _paintVisibleChildren(context, offset),
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(
      result,
      position: Offset(position.dx, position.dy - _paintScrollPixels()),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final parentData = child.parentData! as _HistoryViewportParentData;
    transform.translateByDouble(
      parentData.offset.dx,
      parentData.offset.dy + _paintScrollPixels(),
      0,
      1,
    );
  }

  /// Older rows first: a deleted message's particles drift up over the
  /// rows above it rather than behind them.
  void _paintVisibleChildren(PaintingContext context, Offset offset) {
    final scrollTranslation = Offset(0, _paintScrollPixels());
    var child = lastChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      context.paintChild(child, offset + parentData.offset + scrollTranslation);
      child = parentData.previousSibling;
    }
  }

  double _effectiveScrollPixels() {
    return _offset.pixels.clamp(_scrollMin, _scrollMax).toDouble();
  }

  double _paintScrollPixels() {
    return _offset.pixels;
  }
}

class HistoryGeometry extends ChangeNotifier {
  /// How far the scroll offset was already moved for changes the viewport's
  /// next layout anchors against, so they are not corrected twice.
  double pendingLayoutCorrection = 0;
  int _itemCount = 0;
  int? _resetToken;
  int? _dataToken;
  int? _estimateToken;
  double Function(int index) _estimateExtent = (_) => 56;
  final List<double> _prefixExtents = [0];
  final List<double?> _measuredExtents = [];
  bool _hasQueuedNotification = false;
  bool _isDisposed = false;

  int get itemCount => _itemCount;

  /// See [configure].
  int? get resetToken => _resetToken;

  double extentOfRange(int startIndex, int endIndex) {
    if (startIndex < 0 || startIndex >= _itemCount || endIndex < startIndex) {
      return 0;
    }

    final clampedEndIndex = endIndex < _itemCount ? endIndex : _itemCount - 1;
    return offsetOf(clampedEndIndex + 1) - offsetOf(startIndex);
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }

  /// [resetToken] changes drop every measurement (the layout itself changed).
  /// [dataToken] changes carry measurements over through [previousIndexOf],
  /// which maps a new viewport index to the index the same row had before, so
  /// rows that did not change keep their exact height instead of flashing
  /// back to an estimate. [stableItemCount] is the number of leading viewport
  /// items whose rows are unchanged when the list grows without either token
  /// changing; measurements beyond it are dropped.
  void configure({
    required int itemCount,
    required int resetToken,
    required int dataToken,
    required int estimateToken,
    required int stableItemCount,
    required double Function(int index) estimateExtent,
    required int? Function(int index) previousIndexOf,
  }) {
    _estimateExtent = estimateExtent;
    if (_resetToken != resetToken) {
      _resetToken = resetToken;
      _dataToken = dataToken;
      _estimateToken = estimateToken;
      _itemCount = itemCount;
      _measuredExtents
        ..clear()
        ..length = itemCount;
      _clearPrefixExtents();
      _scheduleNotification();
      return;
    }

    if (_dataToken != dataToken) {
      _dataToken = dataToken;
      _estimateToken = estimateToken;
      _itemCount = itemCount;
      final previousExtents = List<double?>.of(_measuredExtents);
      _measuredExtents
        ..clear()
        ..length = itemCount;
      for (var index = 0; index < itemCount; index++) {
        final previousIndex = previousIndexOf(index);
        if (previousIndex != null &&
            previousIndex >= 0 &&
            previousIndex < previousExtents.length) {
          _measuredExtents[index] = previousExtents[previousIndex];
        }
      }
      _clearPrefixExtents();
      _scheduleNotification();
      return;
    }

    _itemCount = itemCount;
    if (_estimateToken != estimateToken) {
      _estimateToken = estimateToken;
      _dropEstimatedPrefixExtents();
    }
    if (_measuredExtents.length < itemCount) {
      // On history prepend/insert, indices below the insertion point stay
      // stable but everything above it (older messages, history/top-padding
      // rows) moves upward. Do not reuse their measurements for newly
      // revealed messages.
      final firstUnstableIndex = math.max(
        0,
        math.min(_measuredExtents.length - 2, stableItemCount),
      );
      for (var i = firstUnstableIndex; i < _measuredExtents.length; i++) {
        _measuredExtents[i] = null;
      }
      if (_prefixExtents.length > firstUnstableIndex + 1) {
        _prefixExtents.removeRange(
          firstUnstableIndex + 1,
          _prefixExtents.length,
        );
      }
      _measuredExtents.length = itemCount;
    } else if (_measuredExtents.length > itemCount) {
      _measuredExtents.removeRange(itemCount, _measuredExtents.length);
      if (_prefixExtents.length > itemCount + 1) {
        _prefixExtents.removeRange(itemCount + 1, _prefixExtents.length);
      }
    }
  }

  void _clearPrefixExtents() {
    _prefixExtents
      ..clear()
      ..add(0);
  }

  /// Keeps prefix sums that only depend on measured rows and discards the
  /// rest, so cached estimates from a previous estimator are not reused.
  void _dropEstimatedPrefixExtents() {
    var firstEstimatedIndex = 0;
    while (firstEstimatedIndex < _measuredExtents.length &&
        _measuredExtents[firstEstimatedIndex] != null) {
      firstEstimatedIndex++;
    }
    if (_prefixExtents.length > firstEstimatedIndex + 1) {
      _prefixExtents.removeRange(
        firstEstimatedIndex + 1,
        _prefixExtents.length,
      );
    }
  }

  double get estimatedTotalExtent {
    _ensurePrefixThrough(_itemCount);
    return _prefixExtents.last;
  }

  double offsetOf(int index) {
    final clampedIndex = index.clamp(0, _itemCount);
    _ensurePrefixThrough(clampedIndex);
    return _prefixExtents[clampedIndex];
  }

  void invalidateMeasuredExtent(int index) {
    if (index < 0 || index >= _itemCount || _measuredExtents[index] == null) {
      return;
    }

    _measuredExtents[index] = null;
    if (index + 1 < _prefixExtents.length) {
      _prefixExtents.removeRange(index + 1, _prefixExtents.length);
    }
    _scheduleNotification();
  }

  void recordMeasuredExtent(int index, double extent, {bool notify = true}) {
    if (index < 0 || index >= _itemCount || extent < 0) {
      return;
    }

    _ensurePrefixThrough(index + 1);
    _measuredExtents[index] = extent;
    // Compare against the extent actually baked into the prefix sums rather
    // than the current estimate: the prefix may still hold an estimate made
    // with an older estimator (e.g. the history row while it was hidden).
    final prefixExtent = _prefixExtents[index + 1] - _prefixExtents[index];
    final delta = extent - prefixExtent;
    if (delta.abs() <= 0.5) {
      return;
    }

    for (var i = index + 1; i < _prefixExtents.length; i++) {
      _prefixExtents[i] += delta;
    }
    if (notify) {
      _scheduleNotification();
    }
  }

  void requestWindowRefresh() {
    _scheduleNotification();
  }

  int indexAtOffset(double scrollOffset) {
    if (_itemCount <= 0) {
      return 0;
    }

    final targetOffset = scrollOffset.clamp(0, double.infinity).toDouble();
    _ensurePrefixPast(targetOffset);
    var low = 0;
    var high = _prefixExtents.length - 1;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_prefixExtents[mid] <= targetOffset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }

    return (low - 1).clamp(0, _itemCount - 1);
  }

  void _ensurePrefixPast(double scrollOffset) {
    while (_prefixExtents.length <= _itemCount &&
        _prefixExtents.last <= scrollOffset) {
      _appendNextExtent();
    }
  }

  void _ensurePrefixThrough(int exclusiveIndex) {
    final targetIndex = exclusiveIndex.clamp(0, _itemCount);
    while (_prefixExtents.length <= targetIndex) {
      _appendNextExtent();
    }
  }

  void _appendNextExtent() {
    final index = _prefixExtents.length - 1;
    if (index >= _itemCount) {
      return;
    }

    _prefixExtents.add(_prefixExtents.last + _extentFor(index));
  }

  double _extentFor(int index) {
    return _measuredExtents[index] ?? _estimateExtent(index);
  }

  void _scheduleNotification() {
    if (_isDisposed || _hasQueuedNotification) {
      return;
    }

    _hasQueuedNotification = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _hasQueuedNotification = false;
      if (_isDisposed) {
        return;
      }
      notifyListeners();
    });
  }
}
