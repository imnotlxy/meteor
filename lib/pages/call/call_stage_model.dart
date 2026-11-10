// What the call screen lays out, worked out apart from the widgets: which
// tiles there are, which one is in the spotlight, and how a grid of them
// fits the space. None of it depends on who is speaking, so that speaking
// only ever repaints the tile of the one who speaks.
import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart';
import 'package:meteor/services/call/call_media_controller.dart';

/// A tile's key: the membership of a member, the SFU identity of media no
/// membership claims, or this device; and for the screen one of the first
/// two shares, the same with [isScreenShare].
@immutable
class CallTileId {
  const CallTileId._(this._kind, this._value, {this.isScreenShare = false});

  /// This device's own camera.
  static const self = CallTileId._(_TileKind.self, '');

  /// A membership's id is the sending client's choice, so another user's
  /// can be the same: only with the user, whom the server vouches for, and
  /// the device does it name one membership.
  factory CallTileId.of(CallMediaParticipant participant) {
    final member = participant.member;
    if (member != null) {
      return CallTileId._(_TileKind.member, (
        member.userId,
        member.deviceId,
        member.memberId,
      ));
    }
    return CallTileId._(_TileKind.unknown, participant.identity ?? '');
  }

  /// The screen [participant] shares.
  factory CallTileId.screenOf(CallMediaParticipant participant) {
    final person = CallTileId.of(participant);
    return CallTileId._(person._kind, person._value, isScreenShare: true);
  }

  final _TileKind _kind;
  final Object _value;

  /// The tile shows a shared screen rather than its device's camera.
  final bool isScreenShare;

  bool get isSelf => _kind == _TileKind.self;

  /// Whether [participant] is the one this tile shows, its camera or its
  /// screen.
  bool matches(CallMediaParticipant participant) =>
      (isScreenShare
          ? CallTileId.screenOf(participant)
          : CallTileId.of(participant)) ==
      this;

  @override
  bool operator ==(Object other) =>
      other is CallTileId &&
      other._kind == _kind &&
      other._value == _value &&
      other.isScreenShare == isScreenShare;

  @override
  int get hashCode => Object.hash(_kind, _value, isScreenShare);

  @override
  String toString() =>
      'CallTileId(${_kind.name}, $_value${isScreenShare ? ', screen' : ''})';
}

enum _TileKind { self, member, unknown }

enum CallLayout {
  /// Nobody sends video and the call is with one other device: the person,
  /// big, as a voice call shows them.
  voice,

  /// Everyone in tiles of the same size.
  grid,

  /// One tile big, the others in a strip beside or under it.
  spotlight,
}

/// How the call screen is laid out, and with which tiles in which order.
@immutable
class CallStageModel {
  const CallStageModel({
    required this.layout,
    required this.tiles,
    this.spotlight,
    this.pinned = false,
    this.floatingSelf = false,
  });

  final CallLayout layout;

  /// The tiles in the grid or the strip, in order; for [CallLayout.voice]
  /// the one other device, if any.
  final List<CallTileId> tiles;

  /// The big tile of [CallLayout.spotlight], not among [tiles].
  final CallTileId? spotlight;

  /// The user put [spotlight] there, or it is a shared screen that went
  /// there by itself, and either can be taken back out.
  final bool pinned;

  /// The own camera floats over the spotlight rather than taking a tile.
  final bool floatingSelf;

  @override
  bool operator ==(Object other) =>
      other is CallStageModel &&
      other.layout == layout &&
      other.spotlight == spotlight &&
      other.pinned == pinned &&
      other.floatingSelf == floatingSelf &&
      listEquals(other.tiles, tiles);

  @override
  int get hashCode => Object.hash(
    layout,
    spotlight,
    pinned,
    floatingSelf,
    Object.hashAll(tiles),
  );
}

/// The layout of a call with [participants] besides this device, whose own
/// camera is on if [selfVideo], with [pinned] chosen by the user if still
/// there. A shared screen goes into the spotlight by itself unless the user
/// [dismissed] it, or pinned another tile.
CallStageModel callStageOf({
  required List<CallMediaParticipant> participants,
  required bool selfVideo,
  CallTileId? pinned,
  Set<CallTileId> dismissed = const {},
}) {
  final screens = [
    for (final p in participants)
      if (p.hasScreenShare) CallTileId.screenOf(p),
  ];
  final others = [
    for (final p in participants) ...[
      if (p.hasScreenShare) CallTileId.screenOf(p),
      CallTileId.of(p),
    ],
  ];
  final anyVideo =
      selfVideo || screens.isNotEmpty || participants.any((p) => p.hasVideo);
  if (others.length <= 1 && !anyVideo) {
    return CallStageModel(layout: CallLayout.voice, tiles: others);
  }
  final everyone = [...others, if (selfVideo) CallTileId.self];
  // With one tile, there is nothing else to take the spotlight from.
  final spotlight = everyone.length > 1
      ? everyone.contains(pinned)
            ? pinned
            : screens.where((id) => !dismissed.contains(id)).firstOrNull
      : null;
  if (spotlight != null) {
    return CallStageModel(
      layout: CallLayout.spotlight,
      spotlight: spotlight,
      pinned: true,
      tiles: [
        for (final id in everyone)
          if (id != spotlight) id,
      ],
    );
  }
  // Two people face each other, as on a phone call with video.
  if (others.length == 1) {
    return CallStageModel(
      layout: CallLayout.spotlight,
      spotlight: others.single,
      tiles: const [],
      floatingSelf: selfVideo,
    );
  }
  return CallStageModel(layout: CallLayout.grid, tiles: everyone);
}

/// How a grid of tiles fills its space.
@immutable
class CallGridMetrics {
  const CallGridMetrics({
    required this.columns,
    required this.rows,
    required this.tileSize,
  });

  final int columns;

  /// More than fit in the space once tiles would get smaller than the
  /// smallest size: the grid scrolls then, and only the rows in view are
  /// built, and their video received.
  final int rows;
  final Size tileSize;

  bool scrolls(Size area) => rows * tileSize.height > area.height + 0.5;

  @override
  bool operator ==(Object other) =>
      other is CallGridMetrics &&
      other.columns == columns &&
      other.rows == rows &&
      other.tileSize == tileSize;

  @override
  int get hashCode => Object.hash(columns, rows, tileSize);

  @override
  String toString() => 'CallGridMetrics($columns × $rows, $tileSize)';
}

/// Tiles are 16:9 wherever there is room for that.
const callTileAspectRatio = 16 / 9;

/// The largest tiles for [count] in [area] with [spacing] between them:
/// the column count that gives each tile the most area at
/// [callTileAspectRatio], or failing that, with tiles no narrower than
/// [minTileWidth], as many columns as fit, in rows that scroll.
CallGridMetrics callGridOf(
  int count,
  Size area, {
  double spacing = 8,
  double minTileWidth = 160,
}) {
  if (count <= 0 || area.isEmpty) {
    return const CallGridMetrics(columns: 1, rows: 0, tileSize: Size.zero);
  }
  CallGridMetrics? best;
  var bestArea = -1.0;
  for (var columns = 1; columns <= count; columns++) {
    final rows = (count + columns - 1) ~/ columns;
    final cellWidth = (area.width - spacing * (columns - 1)) / columns;
    final cellHeight = (area.height - spacing * (rows - 1)) / rows;
    if (cellWidth <= 0 || cellHeight <= 0) break;
    final width = math.min(cellWidth, cellHeight * callTileAspectRatio);
    final height = width / callTileAspectRatio;
    if (width < minTileWidth) continue;
    // Tiles fill their cell rather than letterbox when the cell is not
    // 16:9; what counts is how much of a tile shows as video.
    final shown = width * height;
    if (shown > bestArea) {
      bestArea = shown;
      best = CallGridMetrics(
        columns: columns,
        rows: rows,
        tileSize: Size(cellWidth, cellHeight),
      );
    }
  }
  if (best != null) return best;
  final columns = math.max(
    1,
    ((area.width + spacing) / (minTileWidth + spacing)).floor(),
  );
  final width = (area.width - spacing * (columns - 1)) / columns;
  return CallGridMetrics(
    columns: columns,
    rows: (count + columns - 1) ~/ columns,
    tileSize: Size(width, width / callTileAspectRatio),
  );
}
