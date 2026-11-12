part of 'message_list.dart';

/// What selecting a range of rows needs to know of the list they are in.
abstract interface class _SelectableRows {
  /// The messages of the rows, oldest first.
  List<ChatMessage> get messages;

  /// The message whose row is at [globalPosition]. With [orNearest], a
  /// position above or below all rows, or off the list, gives the message
  /// nearest to it; null only when there is none.
  ChatMessage? messageAt(Offset globalPosition, {required bool orNearest});

  /// Scrolls just far enough to show the message.
  void showMessage(String messageId);
}

/// Selects runs of consecutive messages while the selection mode is on.
///
/// A drag along the leading edge, where the check marks are, selects every
/// row it passes when it began on an unselected one, and deselects them when
/// it began on a selected one. A long press that goes on as a drag does the
/// same from anywhere on a row, and so does a drag with the mouse, which
/// does not scroll the list. Going back gives rows back as they were. Near
/// the top and bottom edges the list scrolls along, the faster the closer
/// the pointer is to the edge or the further beyond it.
///
/// Shift with the up or down arrow moves the end of the range by a message.
/// The keyboard has no pointer to tell which list it means when several are
/// selecting, a room beside its thread for one, so it means the one that
/// shows and was last picked: by entering its selection mode, by a pointer
/// coming down on it, or by the focus moving into it.
///
/// The gestures are recognized here and not in the rows, as the row a drag
/// began on is disposed of once the list has scrolled far enough from it.
class _RangeSelectionGestures extends StatefulWidget {
  final MessageSelectionController selection;
  final ScrollController scrollController;
  final _SelectableRows rows;
  final Widget child;

  const _RangeSelectionGestures({
    required this.selection,
    required this.scrollController,
    required this.rows,
    required this.child,
  });

  @override
  State<_RangeSelectionGestures> createState() =>
      _RangeSelectionGesturesState();
}

class _RangeSelectionGesturesState extends State<_RangeSelectionGestures>
    with SingleTickerProviderStateMixin {
  /// The list's side padding, the slot of the check mark and a little of
  /// the row beside it, so that a thumb need not aim.
  static const double _leadingStripWidth = 60;
  static const double _autoScrollZone = 72;
  static const double _slowestAutoScroll = 120;
  static const double _fastestAutoScroll = 1800;

  /// How far beyond the edge the pointer reaches the fastest scrolling.
  static const double _autoScrollOvershoot = 48;

  /// The lists that are mounted, the one picked last at the end.
  static final List<_RangeSelectionGesturesState> _lastPicked = [];

  late final Ticker _autoScroll = createTicker(_handleAutoScrollTick);
  bool _wasSelecting = false;
  Duration _lastAutoScrollTick = Duration.zero;
  Offset? _pointer;

  MessageSelectionController get _selection => widget.selection;

  @override
  void initState() {
    super.initState();
    _lastPicked.insert(0, this);
    _wasSelecting = _selection.isActive;
    _selection.addListener(_handleSelectionChanged);
    HardwareKeyboard.instance.addHandler(_handleKey);
  }

  @override
  void didUpdateWidget(_RangeSelectionGestures oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selection != widget.selection) {
      _stopDrag(oldWidget.selection);
      oldWidget.selection.removeListener(_handleSelectionChanged);
      _selection.addListener(_handleSelectionChanged);
      _wasSelecting = _selection.isActive;
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleKey);
    _selection.removeListener(_handleSelectionChanged);
    _lastPicked.remove(this);
    _autoScroll.dispose();
    super.dispose();
  }

  void _handleSelectionChanged() {
    final isSelecting = _selection.isActive;
    if (isSelecting && !_wasSelecting) {
      _pick();
    }
    _wasSelecting = isSelecting;
  }

  void _pick() {
    _lastPicked
      ..remove(this)
      ..add(this);
  }

  /// Whether the keyboard means this list, of all that could take it.
  bool get _takesKeys {
    for (final list in _lastPicked.reversed) {
      if (list._selection.isActive && list._isShown) {
        return list == this;
      }
    }
    return false;
  }

  bool get _isShown {
    var isShown = true;
    context.visitAncestorElements((element) {
      final widget = element.widget;
      if (widget is Offstage && widget.offstage) {
        isShown = false;
      }
      return isShown;
    });
    return isShown;
  }

  bool _startsOnSelectableRow(PointerDownEvent event) {
    if (!_selection.isActive || _selection.isDragging) {
      return false;
    }
    final message = widget.rows.messageAt(event.position, orNearest: false);
    return message != null && MessageSelectionController.isSelectable(message);
  }

  /// Elsewhere a finger scrolls the list, which the mouse does not do.
  bool _startsDrag(PointerDownEvent event) {
    if (!_startsOnSelectableRow(event)) {
      return false;
    }
    if (event.kind == PointerDeviceKind.mouse) {
      return true;
    }
    final box = context.findRenderObject()! as RenderBox;
    final x = box.globalToLocal(event.position).dx;
    return Directionality.of(context) == TextDirection.rtl
        ? x >= box.size.width - _leadingStripWidth
        : x <= _leadingStripWidth;
  }

  void _startDrag(Offset globalPosition) {
    final message = widget.rows.messageAt(globalPosition, orNearest: false);
    if (message == null || !_selection.isActive) {
      return;
    }
    _selection.startDrag(message);
    if (!_selection.isDragging) {
      return;
    }
    _pointer = globalPosition;
    unawaited(HapticFeedback.selectionClick());
  }

  void _dragTo(Offset globalPosition) {
    if (_pointer == null) {
      return;
    }
    if (!_selection.isDragging) {
      _stopDrag(_selection);
      return;
    }
    _pointer = globalPosition;
    _extendToPointer();
    if (_autoScrollVelocity() != 0 && !_autoScroll.isActive) {
      _lastAutoScrollTick = Duration.zero;
      unawaited(_autoScroll.start());
    }
  }

  void _stopDrag(MessageSelectionController selection) {
    _pointer = null;
    _autoScroll.stop();
    selection.endDrag();
  }

  void _extendToPointer() {
    final pointer = _pointer;
    if (pointer == null) {
      return;
    }
    final target = widget.rows.messageAt(pointer, orNearest: true);
    if (target != null &&
        _selection.extendRangeTo(target, widget.rows.messages)) {
      unawaited(HapticFeedback.selectionClick());
    }
  }

  /// In scroll offset per second, which grows towards older messages.
  double _autoScrollVelocity() {
    final pointer = _pointer;
    final box = context.findRenderObject();
    if (pointer == null || box is! RenderBox || !box.hasSize) {
      return 0;
    }
    final y = box.globalToLocal(pointer).dy;
    final zone = math.min(_autoScrollZone, box.size.height / 4);
    final depthAtTop = zone - y;
    final depthAtBottom = y - (box.size.height - zone);
    final depth = math.max(depthAtTop, depthAtBottom);
    if (depth <= 0) {
      return 0;
    }
    final speed = ui.lerpDouble(
      _slowestAutoScroll,
      _fastestAutoScroll,
      (depth / (zone + _autoScrollOvershoot)).clamp(0.0, 1.0),
    )!;
    return depthAtTop > 0 ? speed : -speed;
  }

  void _handleAutoScrollTick(Duration elapsed) {
    final sinceLastTick = elapsed - _lastAutoScrollTick;
    _lastAutoScrollTick = elapsed;
    final velocity = _autoScrollVelocity();
    if (velocity == 0 || !_selection.isDragging) {
      _autoScroll.stop();
      return;
    }
    final controller = widget.scrollController;
    if (!controller.hasClients) {
      return;
    }
    final position = controller.position;
    final seconds =
        sinceLastTick.inMicroseconds / Duration.microsecondsPerSecond;
    final target = (position.pixels + velocity * seconds)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    // At the oldest loaded message the ticker goes on, as more history may
    // be on its way.
    if (target != position.pixels) {
      controller.jumpTo(target);
      _extendToPointer();
    }
  }

  bool _handleKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        !HardwareKeyboard.instance.isShiftPressed ||
        !mounted ||
        !_selection.isActive ||
        _selection.isDragging) {
      return false;
    }
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -1,
      LogicalKeyboardKey.arrowDown => 1,
      _ => 0,
    };
    if (step == 0 ||
        !_takesKeys ||
        !isRouteOnTop(context) ||
        _isEditingText()) {
      return false;
    }
    final messages = widget.rows.messages;
    final endId = _selection.rangeEndId;
    var index = messages.indexWhere((message) => message.id == endId);
    if (index < 0) {
      return false;
    }
    do {
      index += step;
    } while (index >= 0 &&
        index < messages.length &&
        !MessageSelectionController.isSelectable(messages[index]));
    if (index >= 0 && index < messages.length) {
      _selection.extendRangeTo(messages[index], messages);
      widget.rows.showMessage(messages[index].id);
    }
    return true;
  }

  static bool _isEditingText() =>
      primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() !=
      null;

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (hasFocus) {
        if (hasFocus) {
          _pick();
        }
      },
      child: Listener(onPointerDown: (_) => _pick(), child: _buildGestures()),
    );
  }

  Widget _buildGestures() {
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        _RowDragRecognizer:
            GestureRecognizerFactoryWithHandlers<_RowDragRecognizer>(
              () => _RowDragRecognizer(_startsDrag),
              (_RowDragRecognizer recognizer) => recognizer
                // The row under the pointer when it came down is where the range
                // begins, not the one it reached by the time the drag was told
                // from a tap.
                ..dragStartBehavior = DragStartBehavior.down
                ..onStart = ((details) => _startDrag(details.globalPosition))
                ..onUpdate = ((details) => _dragTo(details.globalPosition))
                ..onEnd = ((_) => _stopDrag(_selection))
                ..onCancel = (() => _stopDrag(_selection)),
            ),
        _RowLongPressRecognizer:
            GestureRecognizerFactoryWithHandlers<_RowLongPressRecognizer>(
              () => _RowLongPressRecognizer(_startsOnSelectableRow),
              (_RowLongPressRecognizer recognizer) => recognizer
                ..onLongPressStart = ((details) =>
                    _startDrag(details.globalPosition))
                ..onLongPressMoveUpdate = ((details) =>
                    _dragTo(details.globalPosition))
                ..onLongPressEnd = ((_) => _stopDrag(_selection))
                ..onLongPressCancel = (() => _stopDrag(_selection)),
            ),
      },
      child: widget.child,
    );
  }
}

/// A vertical drag that only begins where [startsAt] allows, and never from
/// a trackpad's scrolling, which stays with the list.
class _RowDragRecognizer extends VerticalDragGestureRecognizer {
  final bool Function(PointerDownEvent event) startsAt;

  _RowDragRecognizer(this.startsAt);

  @override
  bool isPointerAllowed(PointerEvent event) =>
      event is PointerDownEvent &&
      startsAt(event) &&
      super.isPointerAllowed(event);

  @override
  bool isPointerPanZoomAllowed(PointerPanZoomStartEvent event) => false;
}

class _RowLongPressRecognizer extends LongPressGestureRecognizer {
  final bool Function(PointerDownEvent event) startsAt;

  _RowLongPressRecognizer(this.startsAt);

  @override
  bool isPointerAllowed(PointerDownEvent event) =>
      startsAt(event) && super.isPointerAllowed(event);
}
