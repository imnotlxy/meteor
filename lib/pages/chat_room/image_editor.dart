part of 'chat_room_page.dart';

enum _ImageEditorEntryPoint { attachment, gallery }

enum _ImageEditorTool { pan, doodle, mosaic, crop }

enum _ImageEditorAction { apply, save }

/// What the editor is busy with. Every phase but [idle] works on the base
/// image, so no edit may start until it ends.
enum _EditorPhase { loading, idle, transforming, restoringHistory, completing }

enum _CropDragTarget {
  none,
  move,
  topLeft,
  topRight,
  bottomLeft,
  bottomRight,
  left,
  top,
  right,
  bottom,
}

class _ImageEditorResult {
  final _ImageEditorAction action;
  final Uint8List bytes;
  final int width;
  final int height;

  const _ImageEditorResult({
    required this.action,
    required this.bytes,
    required this.width,
    required this.height,
  });
}

class _ImageEditorSnapshot {
  final int id;
  final int baseImageRevision;
  final Uint8List bytes;
  final List<_EditorStroke> strokes;

  const _ImageEditorSnapshot({
    required this.id,
    required this.baseImageRevision,
    required this.bytes,
    required this.strokes,
  });
}

enum _EditorStrokeKind { doodle, mosaic }

/// A freehand stroke in image pixel coordinates. Doodle strokes paint their
/// color; mosaic strokes reveal the pixelated image underneath their path.
class _EditorStroke {
  final _EditorStrokeKind kind;
  final List<Offset> points;
  final Color color;
  final double width;

  const _EditorStroke({
    this.kind = _EditorStrokeKind.doodle,
    required this.points,
    required this.color,
    required this.width,
  });

  bool get isCommittable =>
      kind == _EditorStrokeKind.mosaic ? points.isNotEmpty : points.length > 1;

  _EditorStroke copyWithPoints(List<Offset> points) {
    return _EditorStroke(
      kind: kind,
      color: color,
      width: width,
      points: points,
    );
  }
}

Path _buildDoodlePath(List<Offset> points) {
  final path = Path()..moveTo(points.first.dx, points.first.dy);
  if (points.length == 2) {
    return path..lineTo(points.last.dx, points.last.dy);
  }

  for (var index = 1; index < points.length - 1; index++) {
    final point = points[index];
    final nextPoint = points[index + 1];
    final midpoint = Offset(
      (point.dx + nextPoint.dx) / 2,
      (point.dy + nextPoint.dy) / 2,
    );
    path.quadraticBezierTo(point.dx, point.dy, midpoint.dx, midpoint.dy);
  }

  return path..lineTo(points.last.dx, points.last.dy);
}

void _paintStrokeShape(Canvas canvas, _EditorStroke stroke, Color color) {
  if (stroke.points.length == 1) {
    canvas.drawCircle(
      stroke.points.first,
      stroke.width / 2,
      Paint()..color = color,
    );
    return;
  }

  canvas.drawPath(
    _buildDoodlePath(stroke.points),
    Paint()
      ..color = color
      ..strokeWidth = stroke.width
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round,
  );
}

/// Paints strokes in order, so a mosaic covers earlier doodles and later
/// doodles stay on top of the mosaic. Mosaic strokes are skipped while
/// [mosaicLayer] is still being generated.
void _paintEditorStrokes(
  Canvas canvas,
  List<_EditorStroke> strokes,
  MosaicLayer? mosaicLayer,
) {
  var index = 0;
  while (index < strokes.length) {
    final stroke = strokes[index];
    if (stroke.kind == _EditorStrokeKind.doodle) {
      if (stroke.points.length > 1) {
        _paintStrokeShape(canvas, stroke, stroke.color);
      }
      index++;
      continue;
    }

    var end = index;
    while (end < strokes.length &&
        strokes[end].kind == _EditorStrokeKind.mosaic) {
      end++;
    }
    final mosaicStrokes = strokes.sublist(index, end);
    mosaicLayer?.paintThrough(canvas, (maskCanvas) {
      for (final mosaicStroke in mosaicStrokes) {
        if (mosaicStroke.points.isNotEmpty) {
          _paintStrokeShape(maskCanvas, mosaicStroke, Colors.black);
        }
      }
    });
    index = end;
  }
}

class _ImageEditorPage extends StatefulWidget {
  final Uint8List bytes;
  final _ImageEditorEntryPoint entryPoint;

  const _ImageEditorPage({required this.bytes, required this.entryPoint});

  @override
  State<_ImageEditorPage> createState() => _ImageEditorPageState();
}

class _ImageEditorPageState extends State<_ImageEditorPage> {
  static const int _maxUndoSteps = 16;
  static const double _minViewportScale = 0.05;
  static const double _maxViewportScale = 12;
  static const double _minCropSide = 48;
  static const List<Color> _presetDoodleColors = <Color>[
    Colors.black,
    Colors.white,
    Colors.red,
    Colors.orange,
    Colors.yellow,
    Colors.green,
    Colors.blue,
    Colors.purple,
  ];
  static const List<double> _mosaicBrushScreenWidths = <double>[16, 32, 56];

  final TransformationController _transformationController =
      TransformationController();
  final GlobalKey _canvasKey = GlobalKey();

  final List<_ImageEditorSnapshot> _history = <_ImageEditorSnapshot>[];
  ui.Image? _baseImage;
  Uint8List? _baseBytes;
  List<_EditorStroke> _strokes = const <_EditorStroke>[];
  _EditorStroke? _activeStroke;
  _ImageEditorTool _tool = _ImageEditorTool.pan;
  Color? _selectedDoodleColor;
  int _mosaicBrushIndex = 1;
  ui.Image? _mosaicSource;
  Future<MosaicLayer>? _mosaicLayerFuture;
  MosaicLayer? _mosaicLayer;
  Rect? _cropRect;
  _CropDragTarget _cropDragTarget = _CropDragTarget.none;
  Offset? _lastCropPoint;
  Size _viewportSize = Size.zero;
  double _fitScale = 1;
  int _historyIndex = -1;
  int _nextSnapshotId = 0;
  int _baseImageRevision = 0;
  int _nextBaseImageRevision = 1;
  int _activePointerCount = 0;
  int? _activeDoodlePointer;
  _EditorPhase _phase = _EditorPhase.loading;
  bool _viewportNeedsFit = true;

  @override
  void initState() {
    super.initState();
    _loadInitialImage();
  }

  @override
  void dispose() {
    _transformationController.dispose();
    _baseImage?.dispose();
    _mosaicLayer?.dispose();
    super.dispose();
  }

  Future<void> _loadInitialImage() async {
    final image = await _decodeUiImage(widget.bytes);
    if (!mounted) {
      image.dispose();
      return;
    }

    _baseImage = image;
    _baseBytes = widget.bytes;
    _cropRect = _fullImageRect(image);
    _pushSnapshot(widget.bytes, const <_EditorStroke>[]);
    setState(() {
      _phase = _EditorPhase.idle;
      _viewportNeedsFit = true;
    });
  }

  bool get _hasEditHistory {
    if (_historyIndex < 0 || _historyIndex >= _history.length) {
      return false;
    }

    return _history[_historyIndex].id != 0;
  }

  bool get _isInteractionLocked => _phase != _EditorPhase.idle;

  bool get _canUndo => _historyIndex > 0 && !_isInteractionLocked;

  bool get _canRedo =>
      _historyIndex >= 0 &&
      _historyIndex < _history.length - 1 &&
      !_isInteractionLocked;

  bool get _canComplete {
    return !_isInteractionLocked && _baseImage != null && _baseBytes != null;
  }

  _ImageEditorAction get _completionAction {
    return widget.entryPoint == _ImageEditorEntryPoint.attachment
        ? _ImageEditorAction.apply
        : _ImageEditorAction.save;
  }

  String get _completionLabel {
    final l10n = context.l10n;
    return widget.entryPoint == _ImageEditorEntryPoint.attachment
        ? l10n.done
        : l10n.save;
  }

  IconData get _completionIcon {
    return widget.entryPoint == _ImageEditorEntryPoint.attachment
        ? Icons.check
        : Icons.save_alt_outlined;
  }

  Future<void> _handleBack() async {
    // The export pops this route with its result once it finishes.
    if (_phase == _EditorPhase.completing) {
      return;
    }
    if (_hasEditHistory) {
      final shouldExit = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(context.l10n.imageEditorDiscardTitle),
          content: Text(context.l10n.imageEditorDiscardMessage),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(context.l10n.imageEditorStay),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(context.l10n.imageEditorExit),
            ),
          ],
        ),
      );
      if (shouldExit != true || !mounted) {
        return;
      }
    }

    Navigator.of(context).pop();
  }

  Future<void> _complete() async {
    if (!_canComplete) {
      return;
    }

    setState(() {
      _phase = _EditorPhase.completing;
    });

    try {
      final exported = await _renderCurrentImage();
      if (!mounted) {
        return;
      }

      Navigator.of(context).pop(
        _ImageEditorResult(
          action: _completionAction,
          bytes: exported.bytes,
          width: exported.width,
          height: exported.height,
        ),
      );
    } catch (error) {
      if (!mounted) {
        return;
      }
      showErrorSnackBar(
        context,
        context.l10n.imageEditorExportFailed,
        details: '$error',
        kind: ErrorVisibility.essential,
      );
      setState(() {
        _phase = _EditorPhase.idle;
      });
    }
  }

  Future<void> _undo() async {
    if (!_canUndo) {
      return;
    }

    await _loadSnapshot(_historyIndex - 1);
  }

  Future<void> _redo() async {
    if (!_canRedo) {
      return;
    }

    await _loadSnapshot(_historyIndex + 1);
  }

  Future<void> _loadSnapshot(int index) async {
    final snapshot = _history[index];
    setState(() {
      _phase = _EditorPhase.restoringHistory;
    });

    ui.Image? decodedImage;
    try {
      final usesCurrentBaseImage =
          snapshot.baseImageRevision == _baseImageRevision &&
          _baseImage != null;
      if (!usesCurrentBaseImage) {
        decodedImage = await _decodeUiImage(snapshot.bytes);
      }
      if (!mounted) {
        decodedImage?.dispose();
        return;
      }

      final image = decodedImage ?? _baseImage!;
      if (decodedImage != null) {
        _replaceBaseImage(decodedImage, snapshot.bytes);
        decodedImage = null;
      }
      if (_containsMosaic(snapshot.strokes)) {
        await _ensureMosaicLayer();
        if (!mounted) {
          return;
        }
      }
      setState(() {
        _baseImageRevision = snapshot.baseImageRevision;
        _historyIndex = index;
        _strokes = _copyStrokes(snapshot.strokes);
        _activeStroke = null;
        _cropRect = _fullImageRect(image);
        _cropDragTarget = _CropDragTarget.none;
        _lastCropPoint = null;
        _activeDoodlePointer = null;
        _activePointerCount = 0;
        _phase = _EditorPhase.idle;
      });
    } catch (error) {
      decodedImage?.dispose();
      if (!mounted) {
        return;
      }
      showErrorSnackBar(
        context,
        context.l10n.imageEditorRestoreFailed,
        details: '$error',
      );
      setState(() {
        _phase = _EditorPhase.idle;
      });
    }
  }

  Future<void> _rotateRight() async {
    await _commitRasterTransform((image) async {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.translate(image.height.toDouble(), 0);
      canvas.rotate(math.pi / 2);
      canvas.drawImage(image, Offset.zero, Paint());
      return recorder.endRecording().toImage(image.height, image.width);
    });
  }

  Future<void> _flipHorizontal() async {
    await _commitRasterTransform((image) async {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.translate(image.width.toDouble(), 0);
      canvas.scale(-1, 1);
      canvas.drawImage(image, Offset.zero, Paint());
      return recorder.endRecording().toImage(image.width, image.height);
    });
  }

  Future<void> _flipVertical() async {
    await _commitRasterTransform((image) async {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.translate(0, image.height.toDouble());
      canvas.scale(1, -1);
      canvas.drawImage(image, Offset.zero, Paint());
      return recorder.endRecording().toImage(image.width, image.height);
    });
  }

  Future<void> _commitRasterTransform(
    Future<ui.Image> Function(ui.Image image) transform,
  ) async {
    if (_isInteractionLocked || _baseImage == null) {
      return;
    }

    setState(() {
      _phase = _EditorPhase.transforming;
    });

    ui.Image? renderedImage;
    ui.Image? transformedImage;
    try {
      final rendered = await _renderCurrentImage();
      renderedImage = await _decodeUiImage(rendered.bytes);
      transformedImage = await transform(renderedImage);
      final transformedBytes = await _encodePng(transformedImage);
      if (!mounted) {
        return;
      }

      _replaceBaseImage(transformedImage, transformedBytes);
      transformedImage = null;
      _baseImageRevision = _nextBaseImageRevision++;
      _pushSnapshot(transformedBytes, const <_EditorStroke>[]);
      setState(() {
        _strokes = const <_EditorStroke>[];
        _activeStroke = null;
        _cropRect = _fullImageRect(_baseImage!);
        _phase = _EditorPhase.idle;
        _viewportNeedsFit = true;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      showErrorSnackBar(
        context,
        context.l10n.imageEditorEditFailed,
        details: '$error',
      );
      setState(() {
        _phase = _EditorPhase.idle;
      });
    } finally {
      renderedImage?.dispose();
      transformedImage?.dispose();
    }
  }

  Future<void> _applyCrop() async {
    final cropRect = _normalizedCropRect();
    if (_isInteractionLocked || _baseImage == null || cropRect == null) {
      return;
    }

    final image = _baseImage!;
    final fullRect = _fullImageRect(image);
    if ((cropRect.left - fullRect.left).abs() < 0.5 &&
        (cropRect.top - fullRect.top).abs() < 0.5 &&
        (cropRect.right - fullRect.right).abs() < 0.5 &&
        (cropRect.bottom - fullRect.bottom).abs() < 0.5) {
      return;
    }

    setState(() {
      _phase = _EditorPhase.transforming;
    });

    try {
      final cropped = await _renderCurrentImage(cropRect: cropRect);
      final croppedImage = await _decodeUiImage(cropped.bytes);
      if (!mounted) {
        croppedImage.dispose();
        return;
      }

      _replaceBaseImage(croppedImage, cropped.bytes);
      _baseImageRevision = _nextBaseImageRevision++;
      _pushSnapshot(cropped.bytes, const <_EditorStroke>[]);
      setState(() {
        _strokes = const <_EditorStroke>[];
        _activeStroke = null;
        _cropRect = _fullImageRect(croppedImage);
        _phase = _EditorPhase.idle;
        _viewportNeedsFit = true;
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      showErrorSnackBar(
        context,
        context.l10n.imageEditorCropFailed,
        details: '$error',
      );
      setState(() {
        _phase = _EditorPhase.idle;
      });
    }
  }

  void _pushSnapshot(Uint8List bytes, List<_EditorStroke> strokes) {
    if (_historyIndex < _history.length - 1) {
      _history.removeRange(_historyIndex + 1, _history.length);
    }

    _history.add(
      _ImageEditorSnapshot(
        id: _nextSnapshotId++,
        baseImageRevision: _baseImageRevision,
        bytes: Uint8List.fromList(bytes),
        strokes: _copyStrokes(strokes),
      ),
    );
    if (_history.length > _maxUndoSteps + 1) {
      _history.removeAt(0);
    }
    _historyIndex = _history.length - 1;
  }

  void _replaceBaseImage(ui.Image image, Uint8List bytes) {
    final previousImage = _baseImage;
    _baseImage = image;
    _baseBytes = bytes;
    if (previousImage != null && previousImage != image) {
      previousImage.dispose();
      _discardMosaicLayer();
      if (_tool == _ImageEditorTool.mosaic) {
        _ensureMosaicLayer();
      }
    }
  }

  bool _containsMosaic(List<_EditorStroke> strokes) {
    return strokes.any((stroke) => stroke.kind == _EditorStrokeKind.mosaic);
  }

  /// The pixelated layer is derived from the current base image, so it is
  /// rebuilt whenever a crop, rotation, flip, or undo replaces that image.
  Future<MosaicLayer> _ensureMosaicLayer() {
    final source = _baseImage!;
    final pending = _mosaicLayerFuture;
    if (pending != null && _mosaicSource == source) {
      return pending;
    }

    _discardMosaicLayer();
    final future = MosaicLayer.fromImage(source);
    _mosaicSource = source;
    _mosaicLayerFuture = future;
    future.then(
      (layer) {
        if (!mounted || _mosaicLayerFuture != future) {
          layer.dispose();
          return;
        }
        setState(() {
          _mosaicLayer = layer;
        });
      },
      onError: (Object _) {
        if (_mosaicLayerFuture == future) {
          _mosaicLayerFuture = null;
          _mosaicSource = null;
        }
      },
    );
    return future;
  }

  void _discardMosaicLayer() {
    _mosaicLayer?.dispose();
    _mosaicLayer = null;
    _mosaicLayerFuture = null;
    _mosaicSource = null;
  }

  double get _mosaicBrushWidth {
    final scale = _transformationController.value.getMaxScaleOnAxis();
    final screenWidth = _mosaicBrushScreenWidths[_mosaicBrushIndex];
    return scale <= 0 ? screenWidth : screenWidth / scale;
  }

  void _setTool(_ImageEditorTool tool) {
    setState(() {
      _tool = tool;
      _activeStroke = null;
      _activeDoodlePointer = null;
      if (tool == _ImageEditorTool.crop) {
        _ensureEditableCropRect();
      }
    });
    if (tool == _ImageEditorTool.mosaic && _baseImage != null) {
      _ensureMosaicLayer();
    }
  }

  void _ensureEditableCropRect() {
    final image = _baseImage;
    if (image == null) {
      return;
    }

    final cropRect = _cropRect;
    if (cropRect == null || _isFullImageCropRect(cropRect, image)) {
      _cropRect = _defaultCropRect(image);
    }
  }

  Rect _defaultCropRect(ui.Image image) {
    final bounds = _fullImageRect(image);
    final horizontalInset = _defaultCropInset(image.width.toDouble());
    final verticalInset = _defaultCropInset(image.height.toDouble());
    return Rect.fromLTRB(
      bounds.left + horizontalInset,
      bounds.top + verticalInset,
      bounds.right - horizontalInset,
      bounds.bottom - verticalInset,
    );
  }

  double _defaultCropInset(double extent) {
    final preferredInset = extent * 0.1;
    final maxInset = math.max(0.0, (extent - _minCropSide) / 2);
    return math.min(preferredInset, maxInset).toDouble();
  }

  bool _isFullImageCropRect(Rect rect, ui.Image image) {
    final bounds = _fullImageRect(image);
    return (rect.left - bounds.left).abs() < 0.5 &&
        (rect.top - bounds.top).abs() < 0.5 &&
        (rect.right - bounds.right).abs() < 0.5 &&
        (rect.bottom - bounds.bottom).abs() < 0.5;
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_isInteractionLocked || _baseImage == null) {
      return;
    }

    _activePointerCount++;
    final point = _clampedImagePoint(event.localPosition);
    switch (_tool) {
      case _ImageEditorTool.pan:
        return;
      case _ImageEditorTool.doodle || _ImageEditorTool.mosaic:
        if (_activePointerCount > 1) {
          setState(() {
            _activeStroke = null;
            _activeDoodlePointer = null;
          });
          return;
        }
        if (event.kind == PointerDeviceKind.mouse &&
            event.buttons != kPrimaryButton) {
          return;
        }
        _activeDoodlePointer = event.pointer;
        _activeStroke = _tool == _ImageEditorTool.mosaic
            ? _EditorStroke(
                kind: _EditorStrokeKind.mosaic,
                color: Colors.transparent,
                width: _mosaicBrushWidth,
                points: <Offset>[point],
              )
            : _EditorStroke(
                color:
                    _selectedDoodleColor ??
                    Theme.of(context).colorScheme.primary,
                width: 7,
                points: <Offset>[point],
              );
        setState(() {});
      case _ImageEditorTool.crop:
        _cropDragTarget = _hitTestCropTarget(point);
        _lastCropPoint = point;
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (_isInteractionLocked || _baseImage == null) {
      return;
    }

    final point = _clampedImagePoint(event.localPosition);
    switch (_tool) {
      case _ImageEditorTool.pan:
        return;
      case _ImageEditorTool.doodle || _ImageEditorTool.mosaic:
        if (_activeDoodlePointer != event.pointer) {
          return;
        }
        final activeStroke = _activeStroke;
        if (activeStroke == null) {
          return;
        }
        final points = <Offset>[...activeStroke.points, point];
        setState(() {
          _activeStroke = activeStroke.copyWithPoints(points);
        });
      case _ImageEditorTool.crop:
        _updateCropRect(point);
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    _finishPointerEdit(event.pointer);
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    _finishPointerEdit(event.pointer);
  }

  void _finishPointerEdit(int pointer) {
    _activePointerCount = math.max(0, _activePointerCount - 1);
    switch (_tool) {
      case _ImageEditorTool.pan:
        return;
      case _ImageEditorTool.doodle || _ImageEditorTool.mosaic:
        if (_activeDoodlePointer != pointer) {
          return;
        }
        _activeDoodlePointer = null;
        final activeStroke = _activeStroke;
        if (activeStroke == null) {
          return;
        }
        if (!activeStroke.isCommittable) {
          setState(() {
            _activeStroke = null;
          });
          return;
        }

        final nextStrokes = <_EditorStroke>[..._strokes, activeStroke];
        setState(() {
          _strokes = nextStrokes;
          _activeStroke = null;
        });
        final bytes = _baseBytes;
        if (bytes != null) {
          _pushSnapshot(bytes, nextStrokes);
        }
      case _ImageEditorTool.crop:
        _cropDragTarget = _CropDragTarget.none;
        _lastCropPoint = null;
    }
  }

  void _updateCropRect(Offset point) {
    final image = _baseImage;
    final previousPoint = _lastCropPoint;
    final cropRect = _cropRect;
    if (image == null ||
        previousPoint == null ||
        cropRect == null ||
        _cropDragTarget == _CropDragTarget.none) {
      return;
    }

    final delta = point - previousPoint;
    final bounds = _fullImageRect(image);
    Rect nextRect = cropRect;
    switch (_cropDragTarget) {
      case _CropDragTarget.move:
        nextRect = cropRect.shift(delta);
        if (nextRect.left < bounds.left) {
          nextRect = nextRect.shift(Offset(bounds.left - nextRect.left, 0));
        }
        if (nextRect.top < bounds.top) {
          nextRect = nextRect.shift(Offset(0, bounds.top - nextRect.top));
        }
        if (nextRect.right > bounds.right) {
          nextRect = nextRect.shift(Offset(bounds.right - nextRect.right, 0));
        }
        if (nextRect.bottom > bounds.bottom) {
          nextRect = nextRect.shift(Offset(0, bounds.bottom - nextRect.bottom));
        }
      case _CropDragTarget.topLeft:
        nextRect = Rect.fromLTRB(
          cropRect.left + delta.dx,
          cropRect.top + delta.dy,
          cropRect.right,
          cropRect.bottom,
        );
      case _CropDragTarget.topRight:
        nextRect = Rect.fromLTRB(
          cropRect.left,
          cropRect.top + delta.dy,
          cropRect.right + delta.dx,
          cropRect.bottom,
        );
      case _CropDragTarget.bottomLeft:
        nextRect = Rect.fromLTRB(
          cropRect.left + delta.dx,
          cropRect.top,
          cropRect.right,
          cropRect.bottom + delta.dy,
        );
      case _CropDragTarget.bottomRight:
        nextRect = Rect.fromLTRB(
          cropRect.left,
          cropRect.top,
          cropRect.right + delta.dx,
          cropRect.bottom + delta.dy,
        );
      case _CropDragTarget.left:
        nextRect = Rect.fromLTRB(
          cropRect.left + delta.dx,
          cropRect.top,
          cropRect.right,
          cropRect.bottom,
        );
      case _CropDragTarget.top:
        nextRect = Rect.fromLTRB(
          cropRect.left,
          cropRect.top + delta.dy,
          cropRect.right,
          cropRect.bottom,
        );
      case _CropDragTarget.right:
        nextRect = Rect.fromLTRB(
          cropRect.left,
          cropRect.top,
          cropRect.right + delta.dx,
          cropRect.bottom,
        );
      case _CropDragTarget.bottom:
        nextRect = Rect.fromLTRB(
          cropRect.left,
          cropRect.top,
          cropRect.right,
          cropRect.bottom + delta.dy,
        );
      case _CropDragTarget.none:
        return;
    }

    setState(() {
      _cropRect = _constrainCropRect(nextRect, bounds);
      _lastCropPoint = point;
    });
  }

  _CropDragTarget _hitTestCropTarget(Offset point) {
    final cropRect = _cropRect;
    if (cropRect == null) {
      return _CropDragTarget.none;
    }

    final handleRadius = _cropHandleHitRadius;
    bool near(Offset handle) => (point - handle).distance <= handleRadius;

    if (near(cropRect.topLeft)) {
      return _CropDragTarget.topLeft;
    }
    if (near(cropRect.topRight)) {
      return _CropDragTarget.topRight;
    }
    if (near(cropRect.bottomLeft)) {
      return _CropDragTarget.bottomLeft;
    }
    if (near(cropRect.bottomRight)) {
      return _CropDragTarget.bottomRight;
    }
    if ((point.dx - cropRect.left).abs() <= handleRadius &&
        point.dy >= cropRect.top &&
        point.dy <= cropRect.bottom) {
      return _CropDragTarget.left;
    }
    if ((point.dx - cropRect.right).abs() <= handleRadius &&
        point.dy >= cropRect.top &&
        point.dy <= cropRect.bottom) {
      return _CropDragTarget.right;
    }
    if ((point.dy - cropRect.top).abs() <= handleRadius &&
        point.dx >= cropRect.left &&
        point.dx <= cropRect.right) {
      return _CropDragTarget.top;
    }
    if ((point.dy - cropRect.bottom).abs() <= handleRadius &&
        point.dx >= cropRect.left &&
        point.dx <= cropRect.right) {
      return _CropDragTarget.bottom;
    }
    if (cropRect.contains(point)) {
      return _CropDragTarget.move;
    }

    return _CropDragTarget.none;
  }

  double get _cropHandleHitRadius {
    final scale = _transformationController.value.getMaxScaleOnAxis();
    if (scale <= 0) {
      return 28;
    }

    return math.max(12, 32 / scale);
  }

  Rect _constrainCropRect(Rect rect, Rect bounds) {
    final left = rect.left.clamp(bounds.left, bounds.right - _minCropSide);
    final top = rect.top.clamp(bounds.top, bounds.bottom - _minCropSide);
    final right = rect.right.clamp(left + _minCropSide, bounds.right);
    final bottom = rect.bottom.clamp(top + _minCropSide, bounds.bottom);
    return Rect.fromLTRB(
      left.toDouble(),
      top.toDouble(),
      right.toDouble(),
      bottom.toDouble(),
    );
  }

  Rect? _normalizedCropRect() {
    final image = _baseImage;
    final cropRect = _cropRect;
    if (image == null || cropRect == null) {
      return null;
    }

    return _constrainCropRect(cropRect, _fullImageRect(image));
  }

  Offset _clampedImagePoint(Offset point) {
    final image = _baseImage;
    if (image == null) {
      return point;
    }

    return Offset(
      point.dx.clamp(0, image.width.toDouble()).toDouble(),
      point.dy.clamp(0, image.height.toDouble()).toDouble(),
    );
  }

  void _resetViewportToFit() {
    final image = _baseImage;
    if (image == null || _viewportSize.isEmpty) {
      return;
    }

    final horizontalScale = _viewportSize.width / image.width;
    final verticalScale = _viewportSize.height / image.height;
    _fitScale = math
        .min(horizontalScale, verticalScale)
        .clamp(_minViewportScale, 1.0);
    final dx = (_viewportSize.width - image.width * _fitScale) / 2;
    final dy = (_viewportSize.height - image.height * _fitScale) / 2;
    _transformationController.value = Matrix4.identity()
      ..translateByDouble(dx, dy, 0, 1)
      ..scaleByDouble(_fitScale, _fitScale, _fitScale, 1);
    _viewportNeedsFit = false;
  }

  void _handleViewportSizeChanged(Size nextSize) {
    if (nextSize == _viewportSize) {
      return;
    }

    final previousSize = _viewportSize;
    final image = _baseImage;
    if (image == null ||
        previousSize.isEmpty ||
        nextSize.isEmpty ||
        _viewportNeedsFit) {
      _viewportSize = nextSize;
      return;
    }

    final imageCenter = Offset(image.width / 2, image.height / 2);
    final matrix = _transformationController.value;
    final transformedImageCenter = MatrixUtils.transformPoint(
      matrix,
      imageCenter,
    );
    final centerViewportFraction = Offset(
      transformedImageCenter.dx / previousSize.width,
      transformedImageCenter.dy / previousSize.height,
    );

    _viewportSize = nextSize;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _viewportNeedsFit ||
          _baseImage != image ||
          _viewportSize != nextSize) {
        return;
      }

      _moveImageCenterToViewportFraction(centerViewportFraction);
    });
  }

  void _moveImageCenterToViewportFraction(Offset viewportFraction) {
    final image = _baseImage;
    if (image == null || _viewportSize.isEmpty) {
      return;
    }

    final imageCenter = Offset(image.width / 2, image.height / 2);
    final matrix = _transformationController.value;
    final transformedImageCenter = MatrixUtils.transformPoint(
      matrix,
      imageCenter,
    );
    final targetImageCenter = Offset(
      _viewportSize.width * viewportFraction.dx,
      _viewportSize.height * viewportFraction.dy,
    );
    final delta = targetImageCenter - transformedImageCenter;
    if (delta.distance < 0.5) {
      return;
    }

    final nextMatrix = matrix.clone();
    nextMatrix.storage[12] += delta.dx;
    nextMatrix.storage[13] += delta.dy;
    _transformationController.value = nextMatrix;
  }

  void _zoomBy(double factor) {
    if (_viewportSize.isEmpty) {
      return;
    }

    final matrix = _transformationController.value;
    final currentScale = matrix.getMaxScaleOnAxis();
    final nextScale = (currentScale * factor).clamp(
      _minViewportScale,
      _maxViewportScale,
    );
    _setViewportScale(nextScale.toDouble());
  }

  void _zoomToFit() {
    _resetViewportToFit();
  }

  void _setViewportScale(double nextScale) {
    if (_viewportSize.isEmpty) {
      return;
    }

    final matrix = _transformationController.value;
    final currentScale = matrix.getMaxScaleOnAxis();
    if (currentScale <= 0) {
      return;
    }

    final center = _viewportSize.center(Offset.zero);
    final sceneCenter = _transformationController.toScene(center);
    final scaleFactor = nextScale / currentScale;
    _transformationController.value = matrix.clone()
      ..translateByDouble(sceneCenter.dx, sceneCenter.dy, 0, 1)
      ..scaleByDouble(scaleFactor, scaleFactor, scaleFactor, 1)
      ..translateByDouble(-sceneCenter.dx, -sceneCenter.dy, 0, 1);
  }

  Future<_RenderedImage> _renderCurrentImage({Rect? cropRect}) async {
    final image = _baseImage;
    if (image == null) {
      throw StateError('No image loaded');
    }

    final mosaicLayer = _containsMosaic(_strokes)
        ? await _ensureMosaicLayer()
        : null;
    final sourceRect = cropRect ?? _fullImageRect(image);
    final outputWidth = sourceRect.width.round().clamp(1, 16384);
    final outputHeight = sourceRect.height.round().clamp(1, 16384);
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final outputRect = Rect.fromLTWH(
      0,
      0,
      outputWidth.toDouble(),
      outputHeight.toDouble(),
    );

    canvas.drawImageRect(image, sourceRect, outputRect, Paint());
    canvas.save();
    canvas.clipRect(outputRect);
    canvas.translate(-sourceRect.left, -sourceRect.top);
    _paintEditorStrokes(canvas, _strokes, mosaicLayer);
    canvas.restore();

    final renderedImage = await recorder.endRecording().toImage(
      outputWidth,
      outputHeight,
    );
    try {
      final bytes = await _encodePng(renderedImage);
      return _RenderedImage(
        bytes: bytes,
        width: outputWidth,
        height: outputHeight,
      );
    } finally {
      renderedImage.dispose();
    }
  }

  Rect _fullImageRect(ui.Image image) {
    return Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
  }

  Future<ui.Image> _decodeUiImage(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final codec = await descriptor.instantiateCodec();
        try {
          final frame = await codec.getNextFrame();
          return frame.image;
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  Future<Uint8List> _encodePng(ui.Image image) async {
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    if (byteData == null) {
      throw StateError('PNG encoding failed');
    }
    return byteData.buffer.asUint8List();
  }

  List<_EditorStroke> _copyStrokes(List<_EditorStroke> strokes) {
    return strokes
        .map((stroke) => stroke.copyWithPoints(List<Offset>.of(stroke.points)))
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foregroundColor = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final image = _baseImage;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          _handleBack();
        }
      },
      child: Scaffold(
        backgroundColor: colorScheme.scrim,
        body: Stack(
          children: [
            Positioned.fill(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  _handleViewportSizeChanged(constraints.biggest);
                  if (_viewportNeedsFit) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) {
                        _resetViewportToFit();
                      }
                    });
                  }

                  return image == null
                      ? Center(
                          child: CircularProgressIndicator(
                            color: foregroundColor,
                          ),
                        )
                      : InteractiveViewer(
                          transformationController: _transformationController,
                          constrained: false,
                          minScale: _minViewportScale,
                          maxScale: _maxViewportScale,
                          boundaryMargin: const EdgeInsets.all(double.infinity),
                          panEnabled: _tool == _ImageEditorTool.pan,
                          scaleEnabled: true,
                          trackpadScrollCausesScale: true,
                          child: AnimatedBuilder(
                            animation: _transformationController,
                            builder: (context, child) => _ImageEditorCanvas(
                              key: _canvasKey,
                              image: image,
                              viewportScale: _transformationController.value
                                  .getMaxScaleOnAxis(),
                              strokes: _strokes,
                              activeStroke: _activeStroke,
                              mosaicLayer: _mosaicLayer,
                              cropRect: _tool == _ImageEditorTool.crop
                                  ? _cropRect
                                  : null,
                              onPointerDown: _handlePointerDown,
                              onPointerMove: _handlePointerMove,
                              onPointerUp: _handlePointerUp,
                              onPointerCancel: _handlePointerCancel,
                            ),
                          ),
                        );
                },
              ),
            ),
            PositionedDirectional(
              top: 0,
              start: 0,
              end: 0,
              child: _ImageEditorTopBar(
                foregroundColor: foregroundColor,
                onBack: _handleBack,
                onComplete: _canComplete ? _complete : null,
                completionIcon: _completionIcon,
                completionLabel: _completionLabel,
                isCompleting: _phase == _EditorPhase.completing,
              ),
            ),
            PositionedDirectional(
              start: 0,
              end: 0,
              bottom: 0,
              child: _ImageEditorBottomBar(
                tool: _tool,
                canUndo: _canUndo,
                canRedo: _canRedo,
                isBusy: _isInteractionLocked,
                onToolChanged: _setTool,
                onUndo: _undo,
                onRedo: _redo,
                onRotateRight: _rotateRight,
                onFlipHorizontal: _flipHorizontal,
                onFlipVertical: _flipVertical,
                onApplyCrop: _applyCrop,
                doodleColor:
                    _selectedDoodleColor ??
                    Theme.of(context).colorScheme.primary,
                doodleColors: <Color>[
                  Theme.of(context).colorScheme.primary,
                  ..._presetDoodleColors,
                ],
                onDoodleColorChanged: (color) => setState(() {
                  _selectedDoodleColor = color;
                  _tool = _ImageEditorTool.doodle;
                }),
                mosaicBrushWidths: _mosaicBrushScreenWidths,
                mosaicBrushIndex: _mosaicBrushIndex,
                onMosaicBrushChanged: (index) => setState(() {
                  _mosaicBrushIndex = index;
                }),
                onZoomIn: () => _zoomBy(1.25),
                onZoomOut: () => _zoomBy(0.8),
                onFitToViewport: _zoomToFit,
              ),
            ),
            if (_phase == _EditorPhase.transforming)
              Positioned.fill(
                child: ColoredBox(
                  color: colorScheme.scrim.withValues(alpha: 0.28),
                  child: Center(
                    child: CircularProgressIndicator(color: foregroundColor),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RenderedImage {
  final Uint8List bytes;
  final int width;
  final int height;

  const _RenderedImage({
    required this.bytes,
    required this.width,
    required this.height,
  });
}

class _ImageEditorCanvas extends StatelessWidget {
  final ui.Image image;
  final double viewportScale;
  final List<_EditorStroke> strokes;
  final _EditorStroke? activeStroke;
  final MosaicLayer? mosaicLayer;
  final Rect? cropRect;
  final PointerDownEventListener onPointerDown;
  final PointerMoveEventListener onPointerMove;
  final PointerUpEventListener onPointerUp;
  final PointerCancelEventListener onPointerCancel;

  const _ImageEditorCanvas({
    super.key,
    required this.image,
    required this.viewportScale,
    required this.strokes,
    required this.activeStroke,
    required this.mosaicLayer,
    required this.cropRect,
    required this.onPointerDown,
    required this.onPointerMove,
    required this.onPointerUp,
    required this.onPointerCancel,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: onPointerDown,
      onPointerMove: onPointerMove,
      onPointerUp: onPointerUp,
      onPointerCancel: onPointerCancel,
      child: SizedBox(
        width: image.width.toDouble(),
        height: image.height.toDouble(),
        child: CustomPaint(
          painter: _ImageEditorCanvasPainter(
            image: image,
            viewportScale: viewportScale,
            strokes: strokes,
            activeStroke: activeStroke,
            mosaicLayer: mosaicLayer,
            cropRect: cropRect,
          ),
        ),
      ),
    );
  }
}

class _ImageEditorCanvasPainter extends CustomPainter {
  final ui.Image image;
  final double viewportScale;
  final List<_EditorStroke> strokes;
  final _EditorStroke? activeStroke;
  final MosaicLayer? mosaicLayer;
  final Rect? cropRect;

  const _ImageEditorCanvasPainter({
    required this.image,
    required this.viewportScale,
    required this.strokes,
    required this.activeStroke,
    required this.mosaicLayer,
    required this.cropRect,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final imageRect = Offset.zero & size;
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      imageRect,
      Paint(),
    );
    final activeStroke = this.activeStroke;
    _paintEditorStrokes(
      canvas,
      activeStroke == null
          ? strokes
          : <_EditorStroke>[...strokes, activeStroke],
      mosaicLayer,
    );

    final cropRect = this.cropRect;
    if (cropRect != null) {
      _paintCropOverlay(canvas, size, cropRect);
    }
  }

  void _paintCropOverlay(Canvas canvas, Size size, Rect cropRect) {
    final safeScale = viewportScale <= 0 ? 1.0 : viewportScale;
    final strokeWidth = math.max(1.0, 3 / safeScale).toDouble();
    final handleRadius = math.max(4.0, 10 / safeScale).toDouble();
    final fullRect = Offset.zero & size;
    final overlayPath = Path()
      ..addRect(fullRect)
      ..addRect(cropRect)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(
      overlayPath,
      Paint()..color = Colors.black.withValues(alpha: 0.45),
    );
    canvas.drawRect(
      cropRect,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth,
    );

    final handlePaint = Paint()..color = Colors.white;
    for (final handle in <Offset>[
      cropRect.topLeft,
      cropRect.topRight,
      cropRect.bottomLeft,
      cropRect.bottomRight,
    ]) {
      canvas.drawCircle(handle, handleRadius, handlePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ImageEditorCanvasPainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.viewportScale != viewportScale ||
        oldDelegate.strokes != strokes ||
        oldDelegate.activeStroke != activeStroke ||
        oldDelegate.mosaicLayer != mosaicLayer ||
        oldDelegate.cropRect != cropRect;
  }
}

class _ImageEditorTopBar extends StatelessWidget {
  final Color foregroundColor;
  final VoidCallback onBack;
  final VoidCallback? onComplete;
  final IconData completionIcon;
  final String completionLabel;
  final bool isCompleting;

  const _ImageEditorTopBar({
    required this.foregroundColor,
    required this.onBack,
    required this.onComplete,
    required this.completionIcon,
    required this.completionLabel,
    required this.isCompleting,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final buttonStyle = IconButton.styleFrom(
      foregroundColor: foregroundColor,
      backgroundColor: colorScheme.scrim.withValues(alpha: 0.48),
    );

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          children: [
            IconButton(
              tooltip: context.l10n.imageEditorBack,
              style: buttonStyle,
              icon: const Icon(Icons.arrow_back),
              onPressed: onBack,
            ),
            const Spacer(),
            FilledButton.icon(
              onPressed: onComplete,
              icon: isCompleting
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(completionIcon),
              label: Text(completionLabel),
            ),
          ],
        ),
      ),
    );
  }
}

class _ImageEditorBottomBar extends StatelessWidget {
  final _ImageEditorTool tool;
  final bool canUndo;
  final bool canRedo;
  final bool isBusy;
  final ValueChanged<_ImageEditorTool> onToolChanged;
  final VoidCallback onUndo;
  final VoidCallback onRedo;
  final VoidCallback onRotateRight;
  final VoidCallback onFlipHorizontal;
  final VoidCallback onFlipVertical;
  final VoidCallback onApplyCrop;
  final Color doodleColor;
  final List<Color> doodleColors;
  final ValueChanged<Color> onDoodleColorChanged;
  final List<double> mosaicBrushWidths;
  final int mosaicBrushIndex;
  final ValueChanged<int> onMosaicBrushChanged;
  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final VoidCallback onFitToViewport;

  const _ImageEditorBottomBar({
    required this.tool,
    required this.canUndo,
    required this.canRedo,
    required this.isBusy,
    required this.onToolChanged,
    required this.onUndo,
    required this.onRedo,
    required this.onRotateRight,
    required this.onFlipHorizontal,
    required this.onFlipVertical,
    required this.onApplyCrop,
    required this.doodleColor,
    required this.doodleColors,
    required this.onDoodleColorChanged,
    required this.mosaicBrushWidths,
    required this.mosaicBrushIndex,
    required this.onMosaicBrushChanged,
    required this.onZoomIn,
    required this.onZoomOut,
    required this.onFitToViewport,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.surface.withValues(alpha: 0.94),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: colorScheme.outlineVariant.withValues(alpha: 0.35),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 4,
              runSpacing: 4,
              children: [
                _EditorToolButton(
                  tooltip: l10n.imageEditorMoveCanvas,
                  icon: Icons.pan_tool_outlined,
                  selected: tool == _ImageEditorTool.pan,
                  onPressed: isBusy
                      ? null
                      : () => onToolChanged(_ImageEditorTool.pan),
                ),
                _EditorToolButton(
                  tooltip: l10n.imageEditorDoodle,
                  icon: Icons.brush_outlined,
                  selected: tool == _ImageEditorTool.doodle,
                  onPressed: isBusy
                      ? null
                      : () => onToolChanged(_ImageEditorTool.doodle),
                ),
                _EditorToolButton(
                  tooltip: l10n.imageEditorMosaic,
                  icon: Icons.grid_on,
                  selected: tool == _ImageEditorTool.mosaic,
                  onPressed: isBusy
                      ? null
                      : () => onToolChanged(_ImageEditorTool.mosaic),
                ),
                _EditorToolButton(
                  tooltip: l10n.imageEditorCrop,
                  icon: Icons.crop_outlined,
                  selected: tool == _ImageEditorTool.crop,
                  onPressed: isBusy
                      ? null
                      : () => onToolChanged(_ImageEditorTool.crop),
                ),
                IconButton(
                  tooltip: l10n.imageEditorApplyCrop,
                  icon: const Icon(Icons.check),
                  onPressed: isBusy || tool != _ImageEditorTool.crop
                      ? null
                      : onApplyCrop,
                ),
                const SizedBox(width: 6),
                if (tool == _ImageEditorTool.mosaic)
                  for (var index = 0; index < mosaicBrushWidths.length; index++)
                    _MosaicBrushButton(
                      diameter: 8 + index * 7,
                      selected: index == mosaicBrushIndex,
                      enabled: !isBusy,
                      onPressed: () => onMosaicBrushChanged(index),
                    )
                else
                  for (final color in doodleColors)
                    _DoodleColorButton(
                      color: color,
                      selected: color.toARGB32() == doodleColor.toARGB32(),
                      enabled: !isBusy,
                      onPressed: () => onDoodleColorChanged(color),
                    ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: l10n.imageEditorUndo,
                  icon: const Icon(Icons.undo),
                  onPressed: canUndo ? onUndo : null,
                ),
                IconButton(
                  tooltip: l10n.imageEditorRedo,
                  icon: const Icon(Icons.redo),
                  onPressed: canRedo ? onRedo : null,
                ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: l10n.imageEditorRotateRight,
                  icon: const Icon(Icons.rotate_right),
                  onPressed: isBusy ? null : onRotateRight,
                ),
                IconButton(
                  tooltip: l10n.imageEditorFlipHorizontal,
                  icon: const Icon(Icons.flip),
                  onPressed: isBusy ? null : onFlipHorizontal,
                ),
                IconButton(
                  tooltip: l10n.imageEditorFlipVertical,
                  icon: const RotatedBox(
                    quarterTurns: 1,
                    child: Icon(Icons.flip),
                  ),
                  onPressed: isBusy ? null : onFlipVertical,
                ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: l10n.imageEditorZoomOut,
                  icon: const Icon(Icons.remove),
                  onPressed: isBusy ? null : onZoomOut,
                ),
                IconButton(
                  tooltip: l10n.imageEditorFitToViewport,
                  icon: const Icon(Icons.fit_screen_outlined),
                  onPressed: isBusy ? null : onFitToViewport,
                ),
                IconButton(
                  tooltip: l10n.imageEditorZoomIn,
                  icon: const Icon(Icons.add),
                  onPressed: isBusy ? null : onZoomIn,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DoodleColorButton extends StatelessWidget {
  final Color color;
  final bool selected;
  final bool enabled;
  final VoidCallback onPressed;

  const _DoodleColorButton({
    required this.color,
    required this.selected,
    required this.enabled,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final borderColor = selected ? colorScheme.primary : colorScheme.outline;

    return Tooltip(
      message: context.l10n.imageEditorDoodleColor,
      child: InkResponse(
        radius: 20,
        onTap: enabled ? onPressed : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: color,
            border: Border.all(color: borderColor, width: selected ? 3 : 1),
            boxShadow: selected
                ? [
                    BoxShadow(
                      color: colorScheme.primary.withValues(alpha: 0.22),
                      blurRadius: 8,
                    ),
                  ]
                : null,
          ),
          child: selected
              ? Icon(
                  Icons.check,
                  size: 16,
                  color: color.computeLuminance() > 0.55
                      ? Colors.black
                      : Colors.white,
                )
              : null,
        ),
      ),
    );
  }
}

class _MosaicBrushButton extends StatelessWidget {
  final double diameter;
  final bool selected;
  final bool enabled;
  final VoidCallback onPressed;

  const _MosaicBrushButton({
    required this.diameter,
    required this.selected,
    required this.enabled,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Tooltip(
      message: context.l10n.imageEditorMosaicBrushSize,
      child: InkResponse(
        radius: 20,
        onTap: enabled ? onPressed : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          width: 32,
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? colorScheme.primary : colorScheme.outline,
              width: selected ? 3 : 1,
            ),
          ),
          child: Container(
            width: diameter,
            height: diameter,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: selected ? colorScheme.primary : colorScheme.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}

class _EditorToolButton extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final bool selected;
  final VoidCallback? onPressed;

  const _EditorToolButton({
    required this.tooltip,
    required this.icon,
    required this.selected,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: tooltip,
      isSelected: selected,
      icon: Icon(icon),
      selectedIcon: Icon(icon),
      onPressed: onPressed,
    );
  }
}

@visibleForTesting
Widget imageEditorPageForTesting({required Uint8List bytes}) =>
    _ImageEditorPage(
      bytes: bytes,
      entryPoint: _ImageEditorEntryPoint.attachment,
    );
