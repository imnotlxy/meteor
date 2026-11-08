// The tiles of a call with video or with more than two devices: a grid that
// fits them all while they fit and scrolls past that, or one tile in the
// spotlight with the others in a strip.
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/call/call_media_controller.dart';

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
class CallGrid extends StatelessWidget {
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

  Widget _tile(CallTileId id) => CallTile(
    key: ValueKey(id),
    id: id,
    media: media,
    profileOf: profileOf,
    onTogglePin: () => onTogglePin(id),
  );

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final area = constraints.biggest;
        final grid = callGridOf(tiles.length, area, spacing: _spacing);
        if (grid.scrolls(area)) {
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
        final rows = [
          for (var start = 0; start < tiles.length; start += grid.columns)
            tiles.sublist(start, (start + grid.columns).clamp(0, tiles.length)),
        ];
        return Column(
          key: const ValueKey('call-grid'),
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (final (index, row) in rows.indexed) ...[
              if (index > 0) const SizedBox(height: _spacing),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (final (column, id) in row.indexed) ...[
                    if (column > 0) const SizedBox(width: _spacing),
                    SizedBox.fromSize(size: grid.tileSize, child: _tile(id)),
                  ],
                ],
              ),
            ],
          ],
        );
      },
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
