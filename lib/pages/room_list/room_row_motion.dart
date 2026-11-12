import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/veil_transition.dart';

/// Follows the order of the room list's rows, and lets the rows on screen
/// move from one order to the next instead of jumping there.
///
/// A row that keeps its place among the others slides to where the change
/// puts it, a row that comes into the list or jumps into view from outside
/// grows and fades in, and a row that leaves the list shrinks and fades out
/// where it was, as a [LeavingRoomRow] of the row next to it. Rows that are
/// not built take no part, so a change costs no more than the rows on screen.
///
/// A change of many rows at once, such as a filter or a sync after a long
/// time away, and a change of the search query apply at once, as does
/// whatever the list is told to [jumpNext] for. These also end the moves
/// that are still running, whether or not the order changed with them.
///
/// A row on the move is painted away from where the list lays it out, so
/// the list's slivers are each wrapped in a [RoomRowHits], which finds the
/// row under a pointer where it shows.
class RoomRowMotion {
  /// More rows than this coming, going or changing their order at once are
  /// no longer something to follow with the eyes.
  static const int maxChangedRows = 4;

  List<RoomSummary> _rooms = const [];
  String _query = '';
  bool _jumpsNext = false;
  final Map<String, _RoomRowTransitionState> _rows = {};
  RoomRowChange? _change;
  final Map<String, List<RoomSummary>> _leavingAbove = {};
  final Map<String, List<RoomSummary>> _leavingBelow = {};
  final List<RoomSummary> _leavingAlone = [];

  /// Whether the page showed that the list is empty, which it does not
  /// while it loads the list.
  bool _isShownEmpty = false;

  /// What the rows built or updated in this frame start from, if the order
  /// changed in it.
  RoomRowChange? get change => _change;

  /// The rows that left the list from right above [roomId]'s.
  List<RoomSummary> leavingAbove(String roomId) =>
      _leavingAbove[roomId] ?? const [];

  /// The rows that left the list from right below [roomId]'s, which had no
  /// row on screen after them.
  List<RoomSummary> leavingBelow(String roomId) =>
      _leavingBelow[roomId] ?? const [];

  /// The rows that left the list as its last ones, which leaves them no row
  /// to be shown with.
  List<RoomSummary> get leavingAlone => _leavingAlone;

  /// The list as built in the next frame is simply there, with nothing left
  /// moving: the rows already are where a change puts them, as after
  /// dropping a dragged row, or nobody saw where they were last.
  void jumpNext() {
    _jumpsNext = true;
    SchedulerBinding.instance.addPostFrameCallback((_) => _jumpsNext = false);
  }

  /// Whether [roomId] was still leaving.
  bool forgetLeaving(String roomId) {
    final alone = _leavingAlone.length;
    _leavingAlone.removeWhere((room) => room.id == roomId);
    var wasLeaving = _leavingAlone.length != alone;
    for (final leaving in [_leavingAbove, _leavingBelow]) {
      leaving.removeWhere((host, rooms) {
        final before = rooms.length;
        rooms.removeWhere((room) => room.id == roomId);
        wasLeaving |= rooms.length != before;
        return rooms.isEmpty;
      });
    }
    return wasLeaving;
  }

  /// Takes the rows as they are listed now, which may be none. Called while
  /// building the list, before its rows are updated.
  ///
  /// [query] is the search the rows are narrowed to.
  void follow(
    List<RoomSummary> rooms, {
    required String query,
    required Motion motion,
  }) {
    final old = _rooms;
    final isSameSearch = query == _query;
    final wasShown = _rows.isNotEmpty || _isShownEmpty;
    _isShownEmpty = rooms.isEmpty;
    _rooms = rooms;
    _query = query;
    if (motion.isReduced || !isSameSearch || _jumpsNext) {
      _jump(motion);
      return;
    }
    if (identical(rooms, old) || _hasSameOrder(old, rooms)) {
      return;
    }

    final difference = wasShown ? _RowDifference.between(old, rooms) : null;
    if (difference == null || difference.size > maxChangedRows) {
      _jump(motion);
      return;
    }

    final from = <String, double>{
      for (final MapEntry(key: roomId, value: row) in _rows.entries)
        roomId: ?row.visualOffset,
    };
    final listed = {for (final room in rooms) room.id};
    _keepLeavingRowsOf(listed);
    _hostLeavingRows(old, listed: listed, built: from.keys.toSet());
    _announce(
      RoomRowChange._(
        motion: motion,
        from: from,
        entering: {
          for (final roomId in difference.arrived)
            if (!from.containsKey(roomId)) roomId,
        },
      ),
    );
  }

  void _jump(Motion motion) {
    _leavingAbove.clear();
    _leavingBelow.clear();
    _leavingAlone.clear();
    _announce(RoomRowChange._jump(motion));
  }

  static bool _hasSameOrder(List<RoomSummary> old, List<RoomSummary> rooms) {
    if (old.length != rooms.length) {
      return false;
    }
    for (var index = 0; index < rooms.length; index++) {
      if (old[index].id != rooms[index].id) {
        return false;
      }
    }
    return true;
  }

  /// Rows that were leaving stay only while they are still gone and the row
  /// they are shown with is still there.
  void _keepLeavingRowsOf(Set<String> listed) {
    for (final leaving in [_leavingAbove, _leavingBelow]) {
      leaving.removeWhere((host, rooms) {
        rooms.removeWhere((room) => listed.contains(room.id));
        return rooms.isEmpty || !listed.contains(host);
      });
    }
  }

  /// A row that was on screen leaves next to the nearest row that stays and
  /// was on screen too: the one after it, or else the one before it. When
  /// no row stays at all, it leaves alone.
  void _hostLeavingRows(
    List<RoomSummary> old, {
    required Set<String> listed,
    required Set<String> built,
  }) {
    bool stays(RoomSummary room) => listed.contains(room.id);

    for (final (index, room) in old.indexed) {
      if (stays(room) || !built.contains(room.id)) {
        continue;
      }
      final after = old.skip(index + 1).where(stays).firstOrNull;
      if (after != null && built.contains(after.id)) {
        (_leavingAbove[after.id] ??= []).add(room);
        continue;
      }
      final before = old.take(index).where(stays).lastOrNull;
      if (before != null && built.contains(before.id)) {
        (_leavingBelow[before.id] ??= []).add(room);
      } else if (listed.isEmpty) {
        _leavingAlone.add(room);
      }
    }
  }

  /// The rows painted away from where the list lays them out, each with
  /// where that is. The ones painted last, over the others, come first.
  List<(double, _RenderRowShift)> get _rowsOnTheMove {
    final moving = <(double, _RenderRowShift)>[];
    for (final row in _rows.values) {
      final shift = row._renderShift;
      if (shift == null || !shift.attached || !shift.isOnTheMove) {
        continue;
      }
      if (shift._offsetInScrollExtent case final offset?) {
        moving.add((offset, shift));
      }
    }
    return moving..sort((a, b) => b.$1.compareTo(a.$1));
  }

  /// A change is for the rows built or updated in the frame it was found in;
  /// a row built later, by scrolling to it, is simply there.
  void _announce(RoomRowChange change) {
    _change = change;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (identical(_change, change)) {
        _change = null;
      }
    });
  }
}

/// One change of the rows' order, for the rows to start from.
class RoomRowChange {
  RoomRowChange._({
    required this.motion,
    required this._from,
    required this._entering,
  }) : isAnimated = true;

  RoomRowChange._jump(this.motion)
    : isAnimated = false,
      _from = const {},
      _entering = const {};

  final Motion motion;

  /// Whether the rows move to the new order; otherwise they are there at
  /// once, and give up whatever move they were in.
  final bool isAnimated;
  final Map<String, double> _from;
  final Set<String> _entering;
}

/// Which rows came, went, or changed their place among the others between
/// two orders.
class _RowDifference {
  _RowDifference._({required this.arrived, required this.size});

  /// The rows that are new to the list, and those that jumped past others.
  final Set<String> arrived;

  /// How many rows came, went or jumped past others.
  final int size;

  factory _RowDifference.between(
    List<RoomSummary> old,
    List<RoomSummary> rooms,
  ) {
    final oldIndexOf = {
      for (final (index, room) in old.indexed) room.id: index,
    };
    final arrived = <String>{};
    final stayed = <String>[];
    final oldIndices = <int>[];
    for (final room in rooms) {
      final oldIndex = oldIndexOf[room.id];
      if (oldIndex == null) {
        arrived.add(room.id);
      } else {
        stayed.add(room.id);
        oldIndices.add(oldIndex);
      }
    }
    final gone = old.length - stayed.length;
    final inserted = arrived.length;
    final keptOrder = _longestIncreasingRun(oldIndices);
    for (final (position, roomId) in stayed.indexed) {
      if (!keptOrder.contains(position)) {
        arrived.add(roomId);
      }
    }
    return _RowDifference._(
      arrived: arrived,
      size: gone + inserted + stayed.length - keptOrder.length,
    );
  }

  /// The positions of a longest increasing subsequence of [values]: the most
  /// rows that can be said to have kept their order, so that the fewest
  /// count as having jumped.
  static Set<int> _longestIncreasingRun(List<int> values) {
    final tails = <int>[];
    final previous = List<int>.filled(values.length, -1);
    for (var position = 0; position < values.length; position++) {
      var low = 0;
      var high = tails.length;
      while (low < high) {
        final middle = (low + high) >> 1;
        if (values[tails[middle]] < values[position]) {
          low = middle + 1;
        } else {
          high = middle;
        }
      }
      if (low > 0) {
        previous[position] = tails[low - 1];
      }
      if (low == tails.length) {
        tails.add(position);
      } else {
        tails[low] = position;
      }
    }
    final run = <int>{};
    for (
      var position = tails.isEmpty ? -1 : tails.last;
      position >= 0;
      position = previous[position]
    ) {
      run.add(position);
    }
    return run;
  }
}

/// A row of the room list, moved as [motion] says when the list's order
/// changes. [leavingAbove] and [leavingBelow] are the rows that leave the
/// list next to this one.
class RoomRowTransition extends StatefulWidget {
  const RoomRowTransition({
    required this.roomId,
    required this.motion,
    required this.ground,
    this.leavingAbove = const [],
    this.leavingBelow = const [],
    required this.child,
    super.key,
  });

  final String roomId;
  final RoomRowMotion motion;

  /// The color of what the list lies on, which a row coming in fades in
  /// from.
  final Color ground;
  final List<Widget> leavingAbove;
  final List<Widget> leavingBelow;
  final Widget child;

  @override
  State<RoomRowTransition> createState() => _RoomRowTransitionState();
}

class _RoomRowTransitionState extends State<RoomRowTransition>
    with TickerProviderStateMixin {
  /// These keep the row's state while what is around it in this widget
  /// changes.
  final GlobalKey _rowKey = GlobalKey();
  final GlobalKey _shiftKey = GlobalKey();
  RoomRowChange? _followedChange;
  int _shiftCount = 0;
  double? _shiftFrom;
  AnimationController? _shift;
  AnimationController? _enter;
  CurvedAnimation? _entering;
  bool _isEntering = false;

  /// Where the row shows in the list's scroll extent, mid-move or not; null
  /// if it has not been laid out.
  double? get visualOffset {
    final shift = _renderShift;
    return shift != null && shift.attached ? shift.visualOffset : null;
  }

  _RenderRowShift? get _renderShift =>
      _shiftKey.currentContext?.findRenderObject() as _RenderRowShift?;

  @override
  void initState() {
    super.initState();
    widget.motion._rows[widget.roomId] = this;
    _follow(isNew: true);
  }

  @override
  void didUpdateWidget(RoomRowTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    assert(
      widget.roomId == oldWidget.roomId &&
          identical(widget.motion, oldWidget.motion),
    );
    _follow(isNew: false);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced) {
      _settle();
    }
  }

  @override
  void dispose() {
    if (identical(widget.motion._rows[widget.roomId], this)) {
      widget.motion._rows.remove(widget.roomId);
    }
    _entering?.dispose();
    _enter?.dispose();
    _shift?.dispose();
    super.dispose();
  }

  void _follow({required bool isNew}) {
    final change = widget.motion.change;
    if (change == null || identical(change, _followedChange)) {
      return;
    }
    _followedChange = change;
    if (!change.isAnimated) {
      _settle();
      return;
    }
    final from = change._from[widget.roomId];
    if (from != null) {
      _shiftFrom = from;
      _shiftCount++;
      _shift ??= AnimationController(vsync: this, value: 1);
      // Where the row ends up is only known once the list is laid out.
      SchedulerBinding.instance.addPostFrameCallback(
        (_) => _startShift(change),
      );
    } else if (isNew && change._entering.contains(widget.roomId)) {
      final enter = AnimationController(
        vsync: this,
        duration: change.motion.short4,
      );
      _enter = enter;
      _entering = CurvedAnimation(parent: enter, curve: Motion.enter);
      _isEntering = true;
      enter
        ..addStatusListener((status) {
          if (status.isCompleted && _isEntering) {
            setState(() => _isEntering = false);
          }
        })
        ..forward();
    }
  }

  void _startShift(RoomRowChange change) {
    if (!mounted || !identical(change, _followedChange)) {
      return;
    }
    if (!(_renderShift?.takeMeasuredMove() ?? false)) {
      return;
    }
    _shift!
      ..duration = change.motion.medium2
      ..forward(from: 0);
  }

  /// Puts the row where it belongs at once. Only called on the way to a
  /// build.
  void _settle() {
    if (_shift case final shift?) {
      _shiftFrom = null;
      _shiftCount++;
      shift.value = 1;
    }
    _isEntering = false;
    _enter?.value = 1;
  }

  @override
  Widget build(BuildContext context) {
    Widget row = KeyedSubtree(key: _rowKey, child: widget.child);
    if (_entering case final entering? when _isEntering) {
      row = SizeTransition(
        sizeFactor: entering,
        alignment: Alignment.topCenter,
        child: VeilTransition(
          shown: entering,
          color: widget.ground,
          child: row,
        ),
      );
    }
    row = _RowShift(
      key: _shiftKey,
      from: _shiftFrom,
      count: _shiftCount,
      progress: _shift ?? kAlwaysCompleteAnimation,
      // The shift then only moves the row's layer, and paints no row anew.
      child: RepaintBoundary(child: row),
    );
    if (widget.leavingAbove.isEmpty && widget.leavingBelow.isEmpty) {
      return row;
    }
    // The rows that leave give way to this one as they shrink; it does not
    // move over them.
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [...widget.leavingAbove, row, ...widget.leavingBelow],
    );
  }
}

/// Paints the row where it was in the list's scroll extent, [from], and
/// from there along [progress] to where the list lays it out. [count] tells
/// one such move from the next.
class _RowShift extends SingleChildRenderObjectWidget {
  const _RowShift({
    required this.from,
    required this.count,
    required this.progress,
    required super.child,
    super.key,
  });

  final double? from;
  final int count;
  final Animation<double> progress;

  @override
  _RenderRowShift createRenderObject(BuildContext context) =>
      _RenderRowShift(progress: progress)..shiftFrom(count, from);

  @override
  void updateRenderObject(BuildContext context, _RenderRowShift renderObject) {
    renderObject
      ..progress = progress
      ..shiftFrom(count, from);
  }
}

class _RenderRowShift extends RenderProxyBox {
  _RenderRowShift({required this._progress});

  Animation<double> _progress;
  int _count = 0;

  /// Where to move from, until painting finds out how far that is.
  double? _from;

  /// How far from its place the row was when the move began.
  double _distance = 0;

  /// The move was measured, and [progress] has yet to start over for it.
  bool _awaitsStart = false;

  set progress(Animation<double> value) {
    if (identical(value, _progress)) {
      return;
    }
    if (attached) {
      _progress.removeListener(_showShift);
      value.addListener(_showShift);
    }
    _progress = value;
  }

  void shiftFrom(int count, double? from) {
    if (count == _count) {
      return;
    }
    _count = count;
    _from = from;
    if (from == null) {
      _distance = 0;
      _awaitsStart = false;
    }
    markNeedsPaint();
  }

  /// The semantics tree has the row where [applyPaintTransform] puts it,
  /// and only looks again when told to. A move that begins or is given up
  /// needs no telling, as [progress] starts or ends with it.
  void _showShift() {
    markNeedsPaint();
    markNeedsSemanticsUpdate();
  }

  /// Whether painting found the row away from where it was, so that
  /// [progress] is to run. A row that was not painted has nowhere to move
  /// from any more.
  bool takeMeasuredMove() {
    _from = null;
    final moved = _awaitsStart;
    _awaitsStart = false;
    return moved;
  }

  double? get visualOffset {
    final offset = _offsetInScrollExtent;
    return offset == null ? null : offset + _shift;
  }

  bool get isOnTheMove => _shift != 0;

  double get _shift {
    if (_distance == 0) {
      return 0;
    }
    return _awaitsStart
        ? _distance
        : _distance * (1 - Motion.inPlace.transform(_progress.value));
  }

  /// Scrolling does not change this, only what the list has before this row
  /// does.
  double? get _offsetInScrollExtent {
    RenderObject row = this;
    var offsetInListItem = 0.0;
    for (var parent = row.parent; parent != null; parent = row.parent) {
      if (parent is RenderSliver) {
        final parentData = row.parentData;
        // A row kept alive off screen still has the offset it left with.
        final layoutOffset =
            parentData is SliverMultiBoxAdaptorParentData &&
                !parentData.keptAlive
            ? parentData.layoutOffset
            : null;
        return layoutOffset == null
            ? null
            : parent.constraints.precedingScrollExtent +
                  layoutOffset +
                  offsetInListItem;
      }
      if (row.parentData case BoxParentData(:final offset)) {
        offsetInListItem += offset.dy;
      }
      row = parent;
    }
    return null;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _progress.addListener(_showShift);
  }

  @override
  void detach() {
    _progress.removeListener(_showShift);
    super.detach();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_from case final from?) {
      _from = null;
      final distance = from - (_offsetInScrollExtent ?? from);
      // Less than a pixel is rounding, not a move.
      _awaitsStart = distance.abs() >= 1;
      _distance = _awaitsStart ? distance : 0;
    }
    super.paint(context, offset.translate(0, _shift));
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    transform.translateByDouble(0, _shift, 0, 1);
  }

  /// The row is hit where it is painted. What lies between it and the list
  /// would only pass on what falls into the row's place in the layout, so
  /// [RoomRowHits] asks a row on the move directly.
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final shift = _shift;
    if (shift == 0) {
      return super.hitTest(result, position: position);
    }
    if (!size.contains(position.translate(0, -shift)) ||
        !hitTestChildren(result, position: position)) {
      return false;
    }
    result.add(BoxHitTestEntry(this, position));
    return true;
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return result.addWithPaintOffset(
      offset: Offset(0, _shift),
      position: position,
      hitTest: (result, transformed) =>
          super.hitTestChildren(result, position: transformed),
    );
  }
}

/// Wraps one of the slivers of the room list, and lets the rows that
/// [motion] moves be hit where they are painted, before the rows that are in
/// their places.
class RoomRowHits extends SingleChildRenderObjectWidget {
  const RoomRowHits({required this.motion, required Widget sliver, super.key})
    : super(child: sliver);

  final RoomRowMotion motion;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderRoomRowHits(motion);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderObject renderObject,
  ) {
    (renderObject as _RenderRoomRowHits).motion = motion;
  }
}

class _RenderRoomRowHits extends RenderProxySliver {
  _RenderRoomRowHits(this.motion);

  RoomRowMotion motion;

  /// The list paints its rows in their order, so a row laid out further
  /// down than the pointer shows over the row that is in its place there,
  /// and one laid out further up shows under it.
  @override
  bool hitTest(
    SliverHitTestResult result, {
    required double mainAxisPosition,
    required double crossAxisPosition,
  }) {
    final moving = [
      for (final row in motion._rowsOnTheMove)
        if (_holds(row.$2)) row,
    ];
    if (moving.isEmpty) {
      return super.hitTest(
        result,
        mainAxisPosition: mainAxisPosition,
        crossAxisPosition: crossAxisPosition,
      );
    }
    final pointer =
        constraints.precedingScrollExtent +
        constraints.scrollOffset +
        mainAxisPosition;
    final position = Offset(crossAxisPosition, mainAxisPosition);
    final boxResult = BoxHitTestResult.wrap(result);
    bool hits(Iterable<(double, _RenderRowShift)> rows) => rows.any(
      (row) => boxResult.addWithPaintTransform(
        transform: row.$2.getTransformTo(this),
        position: position,
        hitTest: (result, position) =>
            row.$2.hitTest(result, position: position),
      ),
    );
    return hits(moving.where((row) => row.$1 > pointer)) ||
        super.hitTest(
          result,
          mainAxisPosition: mainAxisPosition,
          crossAxisPosition: crossAxisPosition,
        ) ||
        hits(moving.where((row) => row.$1 <= pointer));
  }

  bool _holds(RenderObject row) {
    for (var parent = row.parent; parent != null; parent = parent.parent) {
      if (identical(parent, this)) {
        return true;
      }
    }
    return false;
  }
}

/// A row that left the room list, shrinking and fading out where it was.
/// It shows [child] as it last was and takes no input; [onGone] is called
/// once nothing of it is left on screen.
class LeavingRoomRow extends StatefulWidget {
  const LeavingRoomRow({
    required this.onGone,
    required this.ground,
    required this.child,
    super.key,
  });

  final VoidCallback onGone;

  /// The color of what the list lies on, which the row fades out into.
  final Color ground;
  final Widget child;

  @override
  State<LeavingRoomRow> createState() => _LeavingRoomRowState();
}

class _LeavingRoomRowState extends State<LeavingRoomRow>
    with SingleTickerProviderStateMixin {
  late final AnimationController _leave = AnimationController(vsync: this);
  late final Animation<double> _remaining = Tween<double>(
    begin: 1,
    end: 0,
  ).animate(CurvedAnimation(parent: _leave, curve: Motion.exit));
  bool _isGone = false;

  @override
  void initState() {
    super.initState();
    _leave.addStatusListener((status) {
      if (status.isCompleted) {
        _reportGone();
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final motion = Motion.of(context);
    _leave.duration = motion.short4;
    if (_isGone || _leave.isAnimating && !motion.isReduced) {
      return;
    }
    if (!motion.isReduced) {
      _leave.forward();
      return;
    }
    // The list cannot be told to rebuild while it is building this row.
    _isGone = true;
    _leave.value = 1;
    final onGone = widget.onGone;
    SchedulerBinding.instance.addPostFrameCallback((_) => onGone());
  }

  @override
  void dispose() {
    _leave.dispose();
    if (!_isGone) {
      // Taken off screen with its neighbour before it was done; the list
      // cannot be told to rebuild while its rows are taken down.
      final onGone = widget.onGone;
      SchedulerBinding.instance.addPostFrameCallback((_) => onGone());
    }
    super.dispose();
  }

  void _reportGone() {
    if (_isGone) {
      return;
    }
    _isGone = true;
    widget.onGone();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: ExcludeSemantics(
        child: ExcludeFocus(
          child: SizeTransition(
            sizeFactor: _remaining,
            alignment: Alignment.topCenter,
            child: VeilTransition(
              shown: _remaining,
              color: widget.ground,
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}
