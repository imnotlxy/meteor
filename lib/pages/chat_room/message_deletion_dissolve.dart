part of 'chat_room_page.dart';

// A message deleted while on screen crumbles into particles that drift away,
// and its row resizes smoothly to the deletion note, or to nothing when
// deleted messages are hidden. The row is pictured the moment the deletion
// arrives, while it still shows the message, and each particle is a small
// tile of that picture, so all of them are drawn with one `drawAtlas` call.

/// How a crumbling row's height, and the heights of the rows that change
/// along with it, move from start to end over the animation.
const Curve _dissolveHeightCurve = Interval(
  0.2,
  1,
  curve: Curves.easeInOutCubic,
);

/// Deletions the user asked for on this page. Only these buzz as they
/// crumble: deletions by others arrive through sync and were not the user's
/// doing. Messages deleted together buzz once.
class _OwnDeletions {
  final Map<String, _OwnDeletionBatch> _batchByEventId = {};

  void begin(Iterable<String> eventIds) {
    final batch = _OwnDeletionBatch();
    for (final eventId in eventIds) {
      _batchByEventId[eventId] = batch;
    }
  }

  void cancel(String eventId) => _batchByEventId.remove(eventId);

  /// The batch the user deleted [eventId] in, if any. A message is deleted
  /// only once, so this forgets it.
  _OwnDeletionBatch? settle(String eventId) => _batchByEventId.remove(eventId);
}

class _OwnDeletionBatch {
  bool hasBuzzed = false;
}

/// A deleted message's row on its way from what it showed to what replaces
/// it.
class _MessageDissolve {
  /// The row as it showed the message; `null` when it could not be pictured,
  /// which leaves only the resizing.
  final ui.Image? picture;
  final double pixelRatio;

  /// The part of [picture] that is not blank, in logical pixels.
  final Rect inkBounds;
  final double startHeight;

  /// Whether the deletion note replaces the message; otherwise the row
  /// shrinks away and is dropped from the list once done.
  final bool leavesNote;

  /// How far the row has crumbled, for the rows around it that resize
  /// along with it.
  final ValueNotifier<double> progress = ValueNotifier(0);

  /// Whether the row was ever built to play this.
  bool hasMounted = false;

  bool get isDisposed => _isDisposed;
  bool _isDisposed = false;

  _MessageDissolve({
    required this.picture,
    required this.pixelRatio,
    required this.inkBounds,
    required this.startHeight,
    required this.leavesNote,
  });

  /// Whether [picture] rasterizes, so that its particles show.
  ///
  /// `toImageSync` only queues the rasterization and hands out the picture
  /// right away; when the rasterization fails, that only shows once the
  /// picture is drawn after the failure. Reading the pixels back waits for
  /// the rasterization and fails along with it.
  Future<bool> rasterizes() async {
    final picture = this.picture;
    if (picture == null || _isDisposed) {
      return false;
    }
    try {
      await picture.toByteData();
      return true;
    } on Exception {
      return false;
    }
  }

  void dispose() {
    _isDisposed = true;
    picture?.dispose();
    progress.dispose();
  }
}

/// The message rows that could crumble away, by message id, so that a row
/// can be pictured as it was when its message is deleted.
class _DissolveCaptures {
  final Map<String, _RenderDissolveCapture> _boundaries = {};

  /// Starts the crumbling of the row of [messageId], or returns `null` when
  /// the row is not on screen to be seen crumbling.
  _MessageDissolve? capture(
    String messageId, {
    required double pixelRatio,
    required bool leavesNote,
  }) {
    final boundary = _boundaries[messageId];
    if (boundary == null || !boundary.hasSize || !boundary.attached) {
      return null;
    }
    return _MessageDissolve(
      picture: boundary.picture(pixelRatio),
      pixelRatio: pixelRatio,
      inkBounds: _inkBounds(boundary),
      startHeight: boundary.size.height,
      leavesNote: leavesNote,
    );
  }

  /// Rows span the whole list width while bubbles do not, so the particles
  /// are only cut where something is painted, and peel off from its left
  /// edge rather than from the edge of the list.
  static Rect _inkBounds(RenderBox boundary) {
    final rowBounds = Offset.zero & boundary.size;
    Rect? inkBounds;
    void visit(RenderObject object) {
      if (object is RenderBox && object.hasSize && _paintsInk(object)) {
        final bounds = MatrixUtils.transformRect(
          object.getTransformTo(boundary),
          Offset.zero & object.size,
        );
        inkBounds = inkBounds?.expandToInclude(bounds) ?? bounds;
        return;
      }
      object.visitChildren(visit);
    }

    boundary.visitChildren(visit);
    final ink = inkBounds?.intersect(rowBounds);
    return ink == null || ink.isEmpty ? rowBounds : ink;
  }

  static bool _paintsInk(RenderBox box) =>
      box is RenderParagraph ||
      box is RenderImage ||
      box is RenderDecoratedBox ||
      box is RenderPhysicalModel ||
      box is RenderPhysicalShape ||
      (box is RenderCustomPaint &&
          (box.painter != null || box.foregroundPainter != null));
}

/// Marks a message row as one that can crumble away; see
/// [_DissolveCaptures].
class _DissolveCaptureBoundary extends SingleChildRenderObjectWidget {
  final String messageId;
  final _DissolveCaptures captures;

  const _DissolveCaptureBoundary({
    required this.messageId,
    required this.captures,
    required super.child,
  });

  @override
  _RenderDissolveCapture createRenderObject(BuildContext context) =>
      _RenderDissolveCapture(messageId, captures);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderDissolveCapture renderObject,
  ) {
    renderObject.update(messageId, captures);
  }
}

class _RenderDissolveCapture extends RenderRepaintBoundary {
  String _messageId;
  _DissolveCaptures _captures;

  _RenderDissolveCapture(this._messageId, this._captures);

  void update(String messageId, _DissolveCaptures captures) {
    if (messageId == _messageId && identical(captures, _captures)) {
      return;
    }
    if (attached) {
      _unregister();
    }
    _messageId = messageId;
    _captures = captures;
    if (attached) {
      _captures._boundaries[_messageId] = this;
    }
  }

  void _unregister() {
    if (identical(_captures._boundaries[_messageId], this)) {
      _captures._boundaries.remove(_messageId);
    }
  }

  /// The row as last painted, or `null` when it has not been painted.
  ui.Image? picture(double pixelRatio) {
    // Picturing a row that is waiting to repaint trips an assertion in debug
    // builds; release builds picture what was last painted, which is what
    // the user saw.
    var needsPaint = false;
    assert(() {
      needsPaint = debugNeedsPaint;
      return true;
    }());
    if (needsPaint || layer == null) {
      return null;
    }
    try {
      return toImageSync(pixelRatio: pixelRatio);
    } on Exception {
      return null;
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _captures._boundaries[_messageId] = this;
  }

  @override
  void detach() {
    _unregister();
    super.detach();
  }
}

/// Plays a [_MessageDissolve]: the message crumbles away from left to right
/// while the row resizes to [child], which fades in.
class _DissolvingRow extends StatefulWidget {
  static const Duration duration = Duration(milliseconds: 800);

  final _MessageDissolve dissolve;
  final VoidCallback onFinished;

  /// What replaces the message: its deletion note, or nothing.
  final Widget child;

  const _DissolvingRow({
    super.key,
    required this.dissolve,
    required this.onFinished,
    required this.child,
  });

  @override
  State<_DissolvingRow> createState() => _DissolvingRowState();
}

class _DissolvingRowState extends State<_DissolvingRow>
    with SingleTickerProviderStateMixin {
  // Driven by vsync, so the particles move with every frame the display
  // shows, and by elapsed time, so they move as fast at any refresh rate.
  late final AnimationController _progress = AnimationController(
    vsync: this,
    duration: _DissolvingRow.duration,
  );
  late final CurvedAnimation _childOpacity = CurvedAnimation(
    parent: _progress,
    curve: const Interval(0.45, 1, curve: Curves.easeOut),
  );
  _DissolveParticles? _particles;
  bool _hasFinished = false;

  @override
  void initState() {
    super.initState();
    widget.dissolve.hasMounted = true;
    final picture = widget.dissolve.picture;
    if (picture != null) {
      _particles = _DissolveParticles.cut(
        picture.clone(),
        pixelRatio: widget.dissolve.pixelRatio,
        inkBounds: widget.dissolve.inkBounds,
      );
    }
    _progress
      ..addListener(_shareProgress)
      ..addStatusListener(_handleStatus)
      ..forward();
  }

  void _shareProgress() {
    final dissolve = widget.dissolve;
    if (!dissolve.isDisposed) {
      dissolve.progress.value = _progress.value;
    }
  }

  void _handleStatus(AnimationStatus status) {
    if (status.isCompleted) {
      _finish();
    }
  }

  void _finish() {
    if (_hasFinished) {
      return;
    }
    _hasFinished = true;
    widget.onFinished();
  }

  @override
  void dispose() {
    _childOpacity.dispose();
    _progress.dispose();
    _particles?.dispose();
    if (!_hasFinished) {
      // Scrolled far enough away to be unmounted mid-way: the row settles
      // without being seen. Not right away, as the list must not rebuild
      // while this is torn down.
      _hasFinished = true;
      final onFinished = widget.onFinished;
      SchedulerBinding.instance.addPostFrameCallback((_) => onFinished());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _DissolveBox(
      progress: _progress,
      startHeight: widget.dissolve.startHeight,
      particles: _particles,
      child: FadeTransition(opacity: _childOpacity, child: widget.child),
    );
  }
}

class _DissolveBox extends SingleChildRenderObjectWidget {
  final Animation<double> progress;
  final double startHeight;
  final _DissolveParticles? particles;

  const _DissolveBox({
    required this.progress,
    required this.startHeight,
    required this.particles,
    required super.child,
  });

  @override
  _RenderDissolveBox createRenderObject(BuildContext context) =>
      _RenderDissolveBox(
        progress: progress,
        startHeight: startHeight,
        particles: particles,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderDissolveBox renderObject,
  ) {
    renderObject
      ..progress = progress
      ..startHeight = startHeight
      ..particles = particles;
  }
}

/// Resizes from the message's height to its child's, keeping the bottom edge
/// where it is like the rest of the list, and paints the particles in its
/// own layer, so they scroll along with the row.
class _RenderDissolveBox extends RenderShiftedBox {
  Animation<double> _progress;
  double _startHeight;
  _DissolveParticles? _particles;
  final LayerHandle<ClipRectLayer> _clipLayer = LayerHandle<ClipRectLayer>();

  _RenderDissolveBox({
    required this._progress,
    required this._startHeight,
    required this._particles,
  }) : super(null);

  set progress(Animation<double> value) {
    if (identical(value, _progress)) {
      return;
    }
    if (attached) {
      _progress.removeListener(_handleProgress);
      value.addListener(_handleProgress);
    }
    _progress = value;
    markNeedsLayout();
  }

  set startHeight(double value) {
    if (value == _startHeight) {
      return;
    }
    _startHeight = value;
    markNeedsLayout();
  }

  set particles(_DissolveParticles? value) {
    if (identical(value, _particles)) {
      return;
    }
    _particles = value;
    markNeedsPaint();
  }

  @override
  bool get isRepaintBoundary => true;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress.addListener(_handleProgress);
  }

  @override
  void detach() {
    _progress.removeListener(_handleProgress);
    super.detach();
  }

  @override
  void dispose() {
    _clipLayer.layer = null;
    super.dispose();
  }

  void _handleProgress() {
    markNeedsLayout();
    markNeedsPaint();
  }

  @override
  void performLayout() {
    final child = this.child;
    final width = constraints.maxWidth;
    var endHeight = 0.0;
    if (child != null) {
      child.layout(
        BoxConstraints(minWidth: width, maxWidth: width),
        parentUsesSize: true,
      );
      endHeight = child.size.height;
    }
    final height = ui.lerpDouble(
      _startHeight,
      endHeight,
      _dissolveHeightCurve.transform(_progress.value),
    )!;
    size = constraints.constrain(Size(width, height));
    if (child != null) {
      (child.parentData! as BoxParentData).offset = Offset(
        0,
        size.height - child.size.height,
      );
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child != null && child.size.height > size.height) {
      _clipLayer.layer = context.pushClipRect(
        needsCompositing,
        offset,
        Offset.zero & size,
        super.paint,
        oldLayer: _clipLayer.layer,
      );
    } else {
      _clipLayer.layer = null;
      super.paint(context, offset);
    }
    _particles?.paint(
      context.canvas,
      offset + Offset(0, size.height - _startHeight),
      _progress.value,
    );
  }
}

/// Tiles of a picture that peel off from left to right and drift up and to
/// the right while shrinking and fading.
class _DissolveParticles {
  static const double _tileSize = 4;

  /// Keeps tall media rows from costing more per frame than a text bubble
  /// many times over; their tiles grow instead.
  static const int _maxParticles = 12000;

  /// When the last particle peels off, as a fraction of the whole animation.
  static const double _peelSpread = 0.4;
  static const double _peelJitter = 0.1;

  /// How long a particle drifts once it peeled off.
  static const double _driftDuration = 1 - _peelSpread - _peelJitter;

  // Per particle: centre x, centre y, peel time, drift x, drift rise, spin.
  static const int _stride = 6;

  final ui.Image _picture;
  final double _pixelRatio;
  final double _halfTile;
  final int _count;
  final Float32List _particles;
  final Float32List _sprites;
  final Float32List _transforms;
  final Int32List _colors;
  final Paint _paint = Paint()..filterQuality = FilterQuality.low;
  bool _hasFailed = false;

  _DissolveParticles._(
    this._picture,
    this._pixelRatio,
    this._halfTile,
    this._count,
    this._particles,
    this._sprites,
  ) : _transforms = Float32List(_count * 4),
      _colors = Int32List(_count);

  factory _DissolveParticles.cut(
    ui.Image picture, {
    required double pixelRatio,
    required Rect inkBounds,
  }) {
    final pixelBounds = Rect.fromLTRB(
      (inkBounds.left * pixelRatio).floorToDouble(),
      (inkBounds.top * pixelRatio).floorToDouble(),
      math.min(
        (inkBounds.right * pixelRatio).ceilToDouble(),
        picture.width.toDouble(),
      ),
      math.min(
        (inkBounds.bottom * pixelRatio).ceilToDouble(),
        picture.height.toDouble(),
      ),
    );
    var tile = math.max(1.0, (_tileSize * pixelRatio).roundToDouble());
    final area = pixelBounds.width * pixelBounds.height;
    if (area / (tile * tile) > _maxParticles) {
      tile = math.sqrt(area / _maxParticles).ceilToDouble();
    }
    final columns = math.max(1, (pixelBounds.width / tile).ceil());
    final rows = math.max(1, (pixelBounds.height / tile).ceil());
    final count = columns * rows;
    final particles = Float32List(count * _stride);
    final sprites = Float32List(count * 4);
    final random = math.Random(picture.width * 31 + picture.height);
    var index = 0;
    for (var row = 0; row < rows; row++) {
      for (var column = 0; column < columns; column++) {
        final left = pixelBounds.left + column * tile;
        final top = pixelBounds.top + row * tile;
        sprites
          ..[index * 4] = left
          ..[index * 4 + 1] = top
          ..[index * 4 + 2] = math.min(left + tile, pixelBounds.right)
          ..[index * 4 + 3] = math.min(top + tile, pixelBounds.bottom);
        final across = columns == 1 ? 0.0 : column / (columns - 1);
        particles
          ..[index * _stride] = (left + tile / 2) / pixelRatio
          ..[index * _stride + 1] = (top + tile / 2) / pixelRatio
          ..[index * _stride + 2] =
              across * _peelSpread + random.nextDouble() * _peelJitter
          ..[index * _stride + 3] = 18 + random.nextDouble() * 46
          ..[index * _stride + 4] = 26 + random.nextDouble() * 44
          ..[index * _stride + 5] = (random.nextDouble() - 0.5) * 3;
        index++;
      }
    }
    return _DissolveParticles._(
      picture,
      pixelRatio,
      tile / 2,
      count,
      particles,
      sprites,
    );
  }

  /// [origin] is where the picture's top left corner sits and [progress] the
  /// fraction of the animation that has elapsed.
  void paint(Canvas canvas, Offset origin, double progress) {
    if (_hasFailed) {
      return;
    }
    final particles = _particles;
    final transforms = _transforms;
    final colors = _colors;
    for (var index = 0; index < _count; index++) {
      final base = index * _stride;
      final drift = ((progress - particles[base + 2]) / _driftDuration).clamp(
        0.0,
        1.0,
      );
      final dx = particles[base + 3] * (0.35 * drift + 0.65 * drift * drift);
      final dy = -particles[base + 4] * (0.55 * drift + 0.45 * drift * drift);
      final scale = (1 - 0.75 * drift) / _pixelRatio;
      final angle = particles[base + 5] * drift;
      final scaledCos = scale * math.cos(angle);
      final scaledSin = scale * math.sin(angle);
      final x = origin.dx + particles[base] + dx;
      final y = origin.dy + particles[base + 1] + dy;
      transforms
        ..[index * 4] = scaledCos
        ..[index * 4 + 1] = scaledSin
        ..[index * 4 + 2] = x - scaledCos * _halfTile + scaledSin * _halfTile
        ..[index * 4 + 3] = y - scaledSin * _halfTile - scaledCos * _halfTile;
      final fade = 1 - drift;
      final alpha = (fade * fade * 255).round();
      colors[index] = alpha << 24 | 0xFFFFFF;
    }
    try {
      // Modulating by white keeps each tile's own colours and only fades it.
      canvas.drawRawAtlas(
        _picture,
        transforms,
        _sprites,
        colors,
        BlendMode.modulate,
        null,
        _paint,
      );
    } on ui.PictureRasterizationException {
      // The picture was handed out before it was rasterized, and that
      // failed since: the row resizes without particles.
      _hasFailed = true;
    }
  }

  void dispose() => _picture.dispose();
}

/// Resizes a row in step with a neighbour crumbling away, so that the rows
/// around them stay in place: from the height it had when [transition]
/// began to its child's, or, when [collapses], from its child's to nothing.
/// Without a [transition], it is as tall as its child.
class _HeightTransition extends SingleChildRenderObjectWidget {
  /// The progress of the crumbling neighbour; see [_MessageDissolve.progress].
  final ValueListenable<double>? transition;
  final bool collapses;

  const _HeightTransition({
    required this.transition,
    this.collapses = false,
    required super.child,
  });

  @override
  _RenderHeightTransition createRenderObject(BuildContext context) =>
      _RenderHeightTransition(transition: transition, collapses: collapses);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHeightTransition renderObject,
  ) {
    renderObject
      ..transition = transition
      ..collapses = collapses;
  }
}

/// Keeps the bottom edge of its child where it is, like the rest of the
/// list, and clips whatever does not fit yet.
class _RenderHeightTransition extends RenderShiftedBox {
  ValueListenable<double>? _transition;
  bool _collapses;
  double? _fromHeight;
  final LayerHandle<ClipRectLayer> _clipLayer = LayerHandle<ClipRectLayer>();

  _RenderHeightTransition({required this._transition, required this._collapses})
    : super(null);

  set transition(ValueListenable<double>? value) {
    if (identical(value, _transition)) {
      return;
    }
    if (attached) {
      _transition?.removeListener(markNeedsLayout);
      value?.addListener(markNeedsLayout);
    }
    _transition = value;
    // Set in the same frame as the child changes to what it will be once the
    // neighbour is gone, so the last layout still has the height before.
    _fromHeight = value != null && hasSize ? size.height : null;
    markNeedsLayout();
  }

  set collapses(bool value) {
    if (value == _collapses) {
      return;
    }
    _collapses = value;
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _transition?.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    _transition?.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void dispose() {
    _clipLayer.layer = null;
    super.dispose();
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints, parentUsesSize: true);
    final childHeight = child.size.height;
    var height = childHeight;
    final transition = _transition;
    final fromHeight = _collapses ? childHeight : _fromHeight;
    if (transition != null && fromHeight != null) {
      height = ui.lerpDouble(
        fromHeight,
        _collapses ? 0 : childHeight,
        _dissolveHeightCurve.transform(transition.value),
      )!;
    }
    size = constraints.constrain(Size(child.size.width, height));
    (child.parentData! as BoxParentData).offset = Offset(
      0,
      size.height - childHeight,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child != null && child.size.height > size.height) {
      _clipLayer.layer = context.pushClipRect(
        needsCompositing,
        offset,
        Offset.zero & size,
        super.paint,
        oldLayer: _clipLayer.layer,
      );
    } else {
      _clipLayer.layer = null;
      super.paint(context, offset);
    }
  }
}
