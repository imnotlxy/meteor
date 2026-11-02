import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/widgets/avatar.dart';

typedef RoomLinkLookup = Future<DiscoverRoomEntry?> Function(
  String query, {
  List<String> via,
});

typedef RoomLinkJoin = Future<String> Function(
  String roomIdOrAlias, {
  List<String> via,
});

/// Bottom sheet for a link to a room the user is not in: previews the room
/// and offers to join it through the servers the link names.
///
/// Resolves to the room once it is joined, so the caller can open it; a room
/// the lookup finds joined already resolves right away.
Future<DiscoverRoomEntry?> showRoomLinkSheet(
  BuildContext context,
  MatrixRoomLink link, {
  RoomLinkLookup lookup = Hub.lookupRoomAddress,
  RoomLinkJoin join = Hub.joinDiscoveredRoom,
}) {
  return showModalBottomSheet<DiscoverRoomEntry>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) =>
        _RoomLinkSheet(link: link, lookup: lookup, join: join),
  );
}

class _RoomLinkSheet extends StatefulWidget {
  final MatrixRoomLink link;
  final RoomLinkLookup lookup;
  final RoomLinkJoin join;

  const _RoomLinkSheet({
    required this.link,
    required this.lookup,
    required this.join,
  });

  @override
  State<_RoomLinkSheet> createState() => _RoomLinkSheetState();
}

class _RoomLinkSheetState extends State<_RoomLinkSheet> {
  DiscoverRoomEntry? _room;
  bool _isLookingUp = true;
  bool _isJoining = false;
  HubException? _joinError;
  ModalRoute<Object?>? _route;

  @override
  void initState() {
    super.initState();
    unawaited(_lookUp());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  /// A dismissed sheet stays mounted during its exit animation, when popping
  /// would close whatever route is on top by then, e.g. the sheet of the next
  /// link.
  void _closeWith(DiscoverRoomEntry room) {
    final route = _route;
    if (mounted && route != null && route.isCurrent) {
      Navigator.of(context).pop(room);
    }
  }

  Future<void> _lookUp() async {
    DiscoverRoomEntry? room;
    try {
      room = await widget.lookup(
        widget.link.roomIdOrAlias,
        via: widget.link.via,
      );
    } on HubException {
      // Joining needs only the link, so the sheet stays usable without a
      // preview.
    }
    if (!mounted) {
      return;
    }
    if (room != null && room.isJoined && room.roomId.isNotEmpty) {
      _closeWith(room);
      return;
    }
    setState(() {
      _room = room;
      _isLookingUp = false;
    });
  }

  Future<void> _join() async {
    setState(() {
      _isJoining = true;
      _joinError = null;
    });
    final link = widget.link;
    try {
      final roomId = await widget.join(link.roomIdOrAlias, via: link.via);
      final room = _room;
      _closeWith(
        DiscoverRoomEntry(
          roomId: roomId,
          name: room?.name ?? link.roomIdOrAlias,
          alias: room?.alias ?? link.roomIdOrAlias,
          avatarUrl: room?.avatarUrl,
          isSpace: room?.isSpace ?? false,
          isJoined: true,
        ),
      );
    } on HubException catch (error) {
      if (mounted) {
        setState(() {
          _isJoining = false;
          _joinError = error;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final room = _room;
    final name = room?.name ?? widget.link.roomIdOrAlias;
    final isSpace = room?.isSpace ?? false;
    final address = room == null || room.alias == name ? null : room.alias;
    final joinError = _joinError;

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Avatar(
              name: name,
              avatarUrl: room?.avatarUrl,
              radius: 40,
              isSpace: isSpace,
            ),
            const SizedBox(height: 12),
            Text(
              name,
              textAlign: TextAlign.center,
              style: textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            if (address != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: SelectableText(
                  isSpace ? l10n.discoverSpaceSubtitle(address) : address,
                  textAlign: TextAlign.center,
                  style: textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            if (widget.link.eventId != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  l10n.roomLinkMessageHint,
                  textAlign: TextAlign.center,
                  style: textTheme.bodyMedium,
                ),
              ),
            if (joinError != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(
                  hubErrorMessage(
                    l10n,
                    isSpace
                        ? l10n.discoverJoinSpaceFailed
                        : l10n.discoverJoinFailed,
                    joinError,
                  ),
                  textAlign: TextAlign.center,
                  style: textTheme.bodyMedium?.copyWith(
                    color: colorScheme.error,
                  ),
                ),
              ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _isLookingUp || _isJoining ? null : _join,
                child: _isLookingUp || _isJoining
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(l10n.discoverJoin),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
