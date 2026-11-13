// The tiles of a call with video or with more than two devices: a grid that
// fits them all while they fit and scrolls past that, or one tile in the
// spotlight with the others in a strip.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/theme/motion.dart';

import 'call_stage_model.dart';
import 'call_tile.dart';

const _spacing = 8.0;

class CallVideoStage extends StatelessWidget {
  const CallVideoStage({
    super.key,
    required this.model,
    required this.media,
    required this.profileOf,
    required this.onTogglePin,
  });

  final CallStageModel model;
  final ValueListenable<CallMediaState> media;
  final CallProfileOf profileOf;

  /// Puts a tile in the spotlight, or takes the pinned one out.
  final ValueChanged<CallTileId> onTogglePin;

  @override
  Widget build(BuildContext context) {
    final spotlight = model.spotlight;
    if (model.layout == CallLayout.spotlight && spotlight != null) {
      return _Spotlight(
        model: model,
        spotlight: spotlight,
        media: media,
        profileOf: profileOf,
        onTogglePin: onTogglePin,
      );
    }
    return CallGrid(
      tiles: model.tiles,
      media: media,
      profileOf: profileOf,
      onTogglePin: onTogglePin,
    );
  }
}

/// Tiles of one size, as large as they can be for all of them to fit, or
/// past [callGridOf]'s smallest size, in rows that scroll and are only built
/// while in view.
///
/// While they all fit, someone who comes grows and fades in, someone who
/// leaves fades out where they were, out of reach, and the others move to
/// their new places, keeping their video as it plays.
class CallGrid extends StatefulWidget {
  const CallGrid({
    super.key,
    required this.tiles,
    required this.media,
    required this.profileOf,
    required this.onTogglePin,
  });

  final List<CallTileId> tiles;
  final ValueListenable<CallMediaState> media;
  final CallProfileOf profileOf;
  final ValueChanged<CallTileId> onTogglePin;

  @override
  State<CallGrid> createState() => _CallGridState();
}

/// How large a tile is, relative to its size, before it has come.
const _hiddenTileScale = 0.9;

/// A tile that has left, fading out where it was.
class _LeavingTile {
  const _LeavingTile({
    required this.rect,
    required this.shownFrom,
    required this.child,
  });

  final Rect rect;

  /// How far it was shown when it began to leave.
  final double shownFrom;
  final Widget child;
}

class _CallGridState extends State<CallGrid> with TickerProviderStateMixin {
  /// Only there while tiles come, go or move: a grid at rest needs no
  /// controller and no ticker.
  AnimationController? _controller;

  /// Where the tiles that stay were when the change began.
  var _from = const <CallTileId, Rect>{};

  /// How far each tile that stays was shown when the change began; those
  /// that come start at 0, and the others are shown in full.
  var _shownFrom = const <CallTileId, double>{};
  var _leaving = const <CallTileId, _LeavingTile>{};

  /// The area of the last layout, for where the tiles were when they
  /// change, and the media as the tiles last showed it, for how a tile that
  /// leaves looks.
  Size? _area;
  CallMediaState? _shownMedia;

  static const _move = Motion.inPlace;
  static final _enter = Interval(
    0,
    Durations.short4.inMicroseconds / Durations.medium1.inMicroseconds,
    curve: Motion.enter,
  );
  static final _exit = Interval(
    0,
    Durations.short3.inMicroseconds / Durations.medium1.inMicroseconds,
    curve: Motion.exit,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Motion.of(context).isReduced && _controller != null) {
      _settle();
    }
  }

  @override
  void didUpdateWidget(CallGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (listEquals(oldWidget.tiles, widget.tiles)) return;
    final duration = Motion.of(context).medium1;
    final area = _area;
    if (duration == Duration.zero ||
        area == null ||
        _scrolls(oldWidget.tiles, area) ||
        _scrolls(widget.tiles, area)) {
      _settle();
      return;
    }
    final t = _controller?.value ?? 1;
    final before = _targetsOf(oldWidget.tiles, area);
    final staying = widget.tiles.toSet();
    final from = <CallTileId, Rect>{};
    final shownFrom = <CallTileId, double>{};
    final leaving = <CallTileId, _LeavingTile>{};
    for (final id in oldWidget.tiles) {
      final rect = _rectAt(id, before[id]!, t);
      final shown = _shownAt(id, t);
      if (staying.contains(id)) {
        from[id] = rect;
        if (shown < 1) shownFrom[id] = shown;
        continue;
      }
      final child = _leavingChild(id);
      if (child != null) {
        leaving[id] = _LeavingTile(rect: rect, shownFrom: shown, child: child);
      }
    }
    for (final MapEntry(key: id, value: tile) in _leaving.entries) {
      final shown = tile.shownFrom * (1 - _exit.transform(t));
      if (staying.contains(id)) {
        // Back before it was gone: it comes again from where it got to.
        from[id] = tile.rect;
        shownFrom[id] = shown;
      } else if (shown > 0) {
        leaving[id] = _LeavingTile(
          rect: tile.rect,
          shownFrom: shown,
          child: tile.child,
        );
      }
    }
    final known = {...oldWidget.tiles, ..._leaving.keys};
    for (final id in widget.tiles) {
      if (!known.contains(id)) shownFrom[id] = 0;
    }
    _from = from;
    _shownFrom = shownFrom;
    _leaving = leaving;
    final controller = _controller ??= AnimationController(vsync: this)
      ..addStatusListener(_onStatusChanged);
    controller
      ..duration = duration
      ..forward(from: 0);
  }

  bool _scrolls(List<CallTileId> tiles, Size area) =>
      callGridOf(tiles.length, area, spacing: _spacing).scrolls(area);

  /// How [id] looks once it has left: as it last showed, without the video
  /// that ended with it.
  Widget? _leavingChild(CallTileId id) {
    final media = _shownMedia;
    final view = media == null ? null : callTileViewOf(media, id);
    if (view == null) return null;
    return CallTileLeft(view: view, profileOf: widget.profileOf);
  }

  Rect _rectAt(CallTileId id, Rect target, double t) {
    final from = _from[id];
    return from == null ? target : Rect.lerp(from, target, _move.transform(t))!;
  }

  double _shownAt(CallTileId id, double t) {
    final from = _shownFrom[id];
    return from == null ? 1 : from + (1 - from) * _enter.transform(t);
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status.isCompleted) setState(_settle);
  }

  void _settle() {
    _from = const {};
    _shownFrom = const {};
    _leaving = const {};
    _controller?.dispose();
    _controller = null;
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  /// Where the tiles go: in rows, each in the middle, under each other in
  /// the middle of [area].
  Map<CallTileId, Rect> _targetsOf(List<CallTileId> tiles, Size area) {
    if (tiles.isEmpty) return const {};
    final grid = callGridOf(tiles.length, area, spacing: _spacing);
    final size = grid.tileSize;
    final columns = grid.columns;
    final rows = (tiles.length / columns).ceil();
    final height = rows * size.height + (rows - 1) * _spacing;
    final top = (area.height - height) / 2;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    return {
      for (final (index, id) in tiles.indexed)
        id: () {
          final row = index ~/ columns;
          final inRow = math.min(columns, tiles.length - row * columns);
          final width = inRow * size.width + (inRow - 1) * _spacing;
          final start =
              (area.width - width) / 2 +
              (index % columns) * (size.width + _spacing);
          return Rect.fromLTWH(
            rtl ? area.width - start - size.width : start,
            top + row * (size.height + _spacing),
            size.width,
            size.height,
          );
        }(),
    };
  }

  Widget _tile(CallTileId id) => CallTile(
    key: ValueKey(id),
    id: id,
    media: widget.media,
    profileOf: widget.profileOf,
    onTogglePin: () => widget.onTogglePin(id),
  );

  /// The tiles as [widget] has them, made again only for a new [widget]:
  /// the frames of a change, and its end, then only move them, and leave
  /// their video alone.
  var _built = const <CallTileId, Widget>{};
  CallGrid? _builtFor;

  @override
  Widget build(BuildContext context) {
    final tiles = widget.tiles;
    _shownMedia = widget.media.value;
    if (!identical(_builtFor, widget)) {
      _builtFor = widget;
      _built = {for (final id in tiles) id: _tile(id)};
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final area = constraints.biggest;
        _area = area;
        final grid = callGridOf(tiles.length, area, spacing: _spacing);
        if (grid.scrolls(area)) {
          // A grid that scrolls moves nothing, and what was on its way is
          // where it was going should the grid fit again.
          if (_controller != null) _settle();
          return GridView.builder(
            key: const ValueKey('call-grid-scrolling'),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: grid.columns,
              mainAxisSpacing: _spacing,
              crossAxisSpacing: _spacing,
              childAspectRatio: callTileAspectRatio,
            ),
            itemCount: tiles.length,
            itemBuilder: (context, index) => _tile(tiles[index]),
          );
        }
        final targets = _targetsOf(tiles, area);
        final built = _built;
        return AnimatedBuilder(
          key: const ValueKey('call-grid'),
          animation: _controller ?? kAlwaysCompleteAnimation,
          builder: (context, _) {
            final t = _controller?.value ?? 1;
            return Stack(
              children: [
                // What leaves goes over what moves into its place, so it is
                // seen going.
                for (final id in tiles)
                  Positioned.fromRect(
                    key: ValueKey(id),
                    rect: _rectAt(id, targets[id]!, t),
                    child: _GridCell(
                      shown: _shownAt(id, t),
                      leaving: false,
                      child: built[id]!,
                    ),
                  ),
                for (final MapEntry(key: id, value: tile) in _leaving.entries)
                  Positioned.fromRect(
                    key: ValueKey(id),
                    rect: tile.rect,
                    child: _GridCell(
                      shown: tile.shownFrom * (1 - _exit.transform(t)),
                      leaving: true,
                      child: tile.child,
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }
}

/// A tile in the grid, as far as it is [shown], and out of reach while it
/// is [leaving].
class _GridCell extends StatelessWidget {
  const _GridCell({
    required this.shown,
    required this.leaving,
    required this.child,
  });

  final double shown;
  final bool leaving;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Transform.scale(
      scale: _hiddenTileScale + (1 - _hiddenTileScale) * shown,
      child: Opacity(
        opacity: shown.clamp(0.0, 1.0),
        child: ExcludeFocus(
          excluding: leaving,
          child: ExcludeSemantics(
            excluding: leaving,
            child: IgnorePointer(ignoring: leaving, child: child),
          ),
        ),
      ),
    );
  }
}

/// Beyond this width the strip goes beside the spotlight, else under it.
const _sideStripWidth = 720.0;

class _Spotlight extends StatelessWidget {
  const _Spotlight({
    required this.model,
    required this.spotlight,
    required this.media,
    required this.profileOf,
    required this.onTogglePin,
  });

  final CallStageModel model;
  final CallTileId spotlight;
  final ValueListenable<CallMediaState> media;
  final CallProfileOf profileOf;
  final ValueChanged<CallTileId> onTogglePin;

  @override
  Widget build(BuildContext context) {
    final main = CallTile(
      key: ValueKey(spotlight),
      id: spotlight,
      media: media,
      profileOf: profileOf,
      pinned: model.pinned,
      onTogglePin: model.pinned ? () => onTogglePin(spotlight) : null,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final side = size.width >= _sideStripWidth && size.width > size.height;
        final stage = Stack(
          children: [
            Positioned.fill(child: main),
            if (model.floatingSelf)
              _FloatingSelf(
                area: size,
                media: media,
                profileOf: profileOf,
                onPin: () => onTogglePin(CallTileId.self),
              ),
          ],
        );
        if (model.tiles.isEmpty) return stage;
        final strip = _Strip(
          tiles: model.tiles,
          vertical: side,
          media: media,
          profileOf: profileOf,
          onTogglePin: onTogglePin,
        );
        return side
            ? Row(
                children: [
                  Expanded(child: stage),
                  const SizedBox(width: _spacing),
                  SizedBox(width: 200, child: strip),
                ],
              )
            : Column(
                children: [
                  Expanded(child: stage),
                  const SizedBox(height: _spacing),
                  SizedBox(height: 96, child: strip),
                ],
              );
      },
    );
  }
}

/// The tiles beside the spotlight, built only while in view.
class _Strip extends StatelessWidget {
  const _Strip({
    required this.tiles,
    required this.vertical,
    required this.media,
    required this.profileOf,
    required this.onTogglePin,
  });

  final List<CallTileId> tiles;
  final bool vertical;
  final ValueListenable<CallMediaState> media;
  final CallProfileOf profileOf;
  final ValueChanged<CallTileId> onTogglePin;

  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      key: const ValueKey('call-strip'),
      scrollDirection: vertical ? Axis.vertical : Axis.horizontal,
      itemCount: tiles.length,
      separatorBuilder: (_, _) =>
          const SizedBox(width: _spacing, height: _spacing),
      itemBuilder: (context, index) {
        final id = tiles[index];
        return AspectRatio(
          aspectRatio: callTileAspectRatio,
          child: CallTile(
            key: ValueKey(id),
            id: id,
            media: media,
            profileOf: profileOf,
            compact: true,
            onTogglePin: () => onTogglePin(id),
          ),
        );
      },
    );
  }
}

/// The own camera in a corner over the one other person's.
class _FloatingSelf extends StatelessWidget {
  const _FloatingSelf({
    required this.area,
    required this.media,
    required this.profileOf,
    required this.onPin,
  });

  final Size area;
  final ValueListenable<CallMediaState> media;
  final CallProfileOf profileOf;
  final VoidCallback onPin;

  @override
  Widget build(BuildContext context) {
    final portrait = area.height > area.width;
    final width = (area.shortestSide * (portrait ? 0.32 : 0.26)).clamp(
      96.0,
      280.0,
    );
    final height = portrait ? width * 4 / 3 : width / callTileAspectRatio;
    return PositionedDirectional(
      end: 12,
      bottom: 12,
      width: width,
      height: height,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: Theme.of(context).colorScheme.shadow
                  .withValues(alpha: 0.3),
              blurRadius: 8,
            ),
          ],
        ),
        child: CallTile(
          key: const ValueKey(CallTileId.self),
          id: CallTileId.self,
          media: media,
          profileOf: profileOf,
          compact: true,
          onTogglePin: onPin,
        ),
      ),
    );
  }
}
