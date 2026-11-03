import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Lets a favourite room's row be dragged within the room list's
/// [SliverReorderableList].
///
/// A mouse drags the row as soon as it moves with the button held, like the
/// pinned chats of desktop chat apps, while a click still opens the room.
/// Touch drags the row once it moves after a long press, the gesture that
/// opens the room's menu elsewhere: releasing the long press without moving
/// calls [onHeldInPlace], which opens that menu instead.
class FavouriteDragStart extends StatefulWidget {
  final int index;
  final ValueChanged<Offset> onHeldInPlace;
  final Widget child;

  const FavouriteDragStart({
    super.key,
    required this.index,
    required this.onHeldInPlace,
    required this.child,
  });

  @override
  State<FavouriteDragStart> createState() => _FavouriteDragStartState();
}

class _FavouriteDragStartState extends State<FavouriteDragStart> {
  int? _heldPointer;

  void _handlePointerDown(PointerDownEvent event) {
    final list = SliverReorderableList.maybeOf(context);
    if (list == null) {
      return;
    }
    final isMouse = event.kind == PointerDeviceKind.mouse;
    if (isMouse && event.buttons != kPrimaryButton) {
      return;
    }
    _heldPointer = null;
    list.startItemDragReorder(
      index: widget.index,
      event: event,
      recognizer: isMouse
          ? ImmediateMultiDragGestureRecognizer(debugOwner: this)
          : _HoldThenDragGestureRecognizer(
              debugOwner: this,
              onHeld: () {
                _heldPointer = event.pointer;
                HapticFeedback.mediumImpact();
              },
              onDragStart: () {
                if (_heldPointer == event.pointer) {
                  _heldPointer = null;
                }
              },
            ),
    );
  }

  /// The row is replaced by a gap once a drag starts, so this only runs for
  /// a row still in place, i.e. one held without being dragged.
  void _handlePointerUp(PointerUpEvent event) {
    if (event.pointer != _heldPointer || !mounted) {
      return;
    }
    _heldPointer = null;
    widget.onHeldInPlace(event.position);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: _handlePointerDown,
      onPointerUp: _handlePointerUp,
      onPointerCancel: (event) {
        if (event.pointer == _heldPointer) {
          _heldPointer = null;
        }
      },
      child: widget.child,
    );
  }
}

/// Claims a touch held still for a long press, then starts dragging only
/// once it moves, unlike [DelayedMultiDragGestureRecognizer], which lifts
/// the row as soon as the press is long enough.
class _HoldThenDragGestureRecognizer extends MultiDragGestureRecognizer {
  final VoidCallback onHeld;
  final VoidCallback onDragStart;

  _HoldThenDragGestureRecognizer({
    super.debugOwner,
    required this.onHeld,
    required this.onDragStart,
  });

  @override
  MultiDragPointerState createNewPointerState(PointerDownEvent event) =>
      _HoldThenDragPointerState(
        event.position,
        event.kind,
        gestureSettings,
        onHeld: onHeld,
        onDragStart: onDragStart,
      );

  @override
  String get debugDescription => 'hold then drag';
}

class _HoldThenDragPointerState extends MultiDragPointerState {
  final VoidCallback onHeld;
  final VoidCallback onDragStart;
  Timer? _holdTimer;
  bool _isHeld = false;
  GestureMultiDragStartCallback? _starter;

  _HoldThenDragPointerState(
    super.initialPosition,
    super.kind,
    super.gestureSettings, {
    required this.onHeld,
    required this.onDragStart,
  }) {
    _holdTimer = Timer(kLongPressTimeout, _held);
  }

  void _held() {
    _holdTimer = null;
    _isHeld = true;
    onHeld();
    resolve(GestureDisposition.accepted);
  }

  @override
  void accepted(GestureMultiDragStartCallback starter) {
    _starter = starter;
  }

  @override
  void checkForResolutionAfterMove() {
    final hasLeftSlop =
        pendingDelta!.distance > computeHitSlop(kind, gestureSettings);
    if (!hasLeftSlop) {
      return;
    }
    if (!_isHeld) {
      // Moving before the press is long enough scrolls the list instead.
      _holdTimer?.cancel();
      _holdTimer = null;
      resolve(GestureDisposition.rejected);
      return;
    }
    final starter = _starter;
    if (starter != null) {
      _starter = null;
      onDragStart();
      starter(initialPosition);
    }
  }

  @override
  void dispose() {
    _holdTimer?.cancel();
    super.dispose();
  }
}
