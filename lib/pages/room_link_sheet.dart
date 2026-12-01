import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';
import 'package:meteor/pages/room_preview_details.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/services/account_scope.dart';

typedef RoomLinkLookup = Future<DiscoverRoomEntry?> Function(
  String query, {
  List<String> via,
});

typedef RoomLinkJoin = Future<String> Function(
  String roomIdOrAlias, {
  List<String> via,
});

/// Bottom sheet for a link to a room the user is not in: previews the room
/// and offers to join it through the servers the link names, to accept an
/// invite to it, or to ask to join a room that only lets people in on
/// request. The offer follows the membership sync reports while the sheet is
/// open, so a room joined on another device can be opened from here, and a
/// request's progress shows in place and it can be withdrawn. A room anyone
/// may read shows its recent messages too; none of it is kept once the sheet
/// is closed.
///
/// Resolves to the room once it is joined, so the caller can open it; a room
/// the lookup finds joined already, by the local store or by the server's
/// room summary, resolves right away.
Future<DiscoverRoomEntry?> showRoomLinkSheet(
  BuildContext context,
  MatrixRoomLink link, {
  RoomLinkLookup? lookup,
  RoomLinkJoin? join,
  KnockRoom? knock,
  OwnKnocks Function()? ownKnocks,
  RoomPreviewLoad? previewRoom,
}) {
  return _showSheet(
    context,
    _RoomLinkSheet(
      link: link,
      lookup: lookup ?? context.account.hub.lookupRoomAddress,
      join: join ?? context.account.hub.joinDiscoveredRoom,
      knock: knock ?? context.account.hub.knockRoom,
      ownKnocks: ownKnocks ?? () => OwnKnocks(account: context.account.hub),
      previewRoom: previewRoom,
    ),
  );
}

/// [showRoomLinkSheet] for a room a directory listed, which needs no lookup.
/// [ownKnocks] is the caller's, which then hears of requests sent from the
/// sheet, and stays the caller's to dispose.
Future<DiscoverRoomEntry?> showRoomPreviewSheet(
  BuildContext context,
  DiscoverRoomEntry room, {
  required OwnKnocks ownKnocks,
  RoomLinkJoin? join,
  KnockRoom? knock,
  RoomPreviewLoad? previewRoom,
}) {
  final address = room.alias.isNotEmpty ? room.alias : room.roomId;
  return _showSheet(
    context,
    _RoomLinkSheet(
      link: MatrixRoomLink(address, via: room.via),
      listedRoom: room,
      lookup: (_, {via = const []}) async => room,
      join: join ?? context.account.hub.joinDiscoveredRoom,
      knock: knock ?? context.account.hub.knockRoom,
      ownKnocks: () => ownKnocks,
      ownsKnocks: false,
      previewRoom: previewRoom,
    ),
  );
}

Future<DiscoverRoomEntry?> _showSheet(BuildContext context, Widget sheet) {
  return showModalBottomSheet<DiscoverRoomEntry>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => sheet,
  );
}

class _RoomLinkSheet extends StatefulWidget {
  final MatrixRoomLink link;
  final RoomLinkLookup lookup;
  final RoomLinkJoin join;
  final KnockRoom knock;
  final OwnKnocks Function() ownKnocks;

  /// Whether the sheet disposes of what [ownKnocks] gives it.
  final bool ownsKnocks;
  final RoomPreviewLoad? previewRoom;

  /// The room as a directory listed it, shown right away.
  final DiscoverRoomEntry? listedRoom;

  const _RoomLinkSheet({
    required this.link,
    required this.lookup,
    required this.join,
    required this.knock,
    required this.ownKnocks,
    this.ownsKnocks = true,
    this.previewRoom,
    this.listedRoom,
  });

  @override
  State<_RoomLinkSheet> createState() => _RoomLinkSheetState();
}

class _RoomLinkSheetState extends State<_RoomLinkSheet> {
  late DiscoverRoomEntry? _room = widget.listedRoom;
  late bool _isLookingUp = widget.listedRoom == null;
  bool _isJoining = false;
  HubException? _joinError;
  ModalRoute<Object?>? _route;
  late final OwnKnocks _ownKnocks;

  @override
  void initState() {
    super.initState();
    _ownKnocks = widget.ownKnocks()..addListener(_onOwnKnocksChanged);
    if (_isLookingUp) {
      unawaited(_lookUp());
    }
  }

  @override
  void dispose() {
    _ownKnocks.removeListener(_onOwnKnocksChanged);
    if (widget.ownsKnocks) {
      _ownKnocks.dispose();
    }
    super.dispose();
  }

  void _onOwnKnocksChanged() {
    if (mounted) {
      setState(() {});
    }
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
    // Sync may have told of a later membership while the lookup was on its
    // way, and what it told is the newer of the two.
    if (room != null &&
        room.roomId.isNotEmpty &&
        _ownKnocks.membershipOf(room) == SpaceRoomMembership.joined) {
      _closeWith(_joinedEntry(room.roomId, room));
      return;
    }
    setState(() {
      _room = room;
      _isLookingUp = false;
    });
  }

  Future<void> _askToJoin(DiscoverRoomEntry room) async {
    final link = widget.link;
    final outcome = await showKnockDialog(
      context,
      room: room,
      roomIdOrAlias: link.roomIdOrAlias,
      via: link.via,
      knock: widget.knock,
    );
    if (!mounted || outcome == null) {
      return;
    }
    _ownKnocks.knocked(outcome);
    if (outcome.outcome == JoinSpaceRoomOutcome.joined) {
      _closeWith(_joinedEntry(outcome.roomId));
    }
  }

  DiscoverRoomEntry _joinedEntry(String roomId, [DiscoverRoomEntry? found]) {
    final room = found ?? _room;
    final link = widget.link;
    return DiscoverRoomEntry(
      roomId: roomId,
      name: room?.name ?? link.roomIdOrAlias,
      alias: room?.alias ?? link.roomIdOrAlias,
      avatarUrl: room?.avatarUrl,
      isSpace: room?.isSpace ?? false,
      membership: SpaceRoomMembership.joined,
    );
  }

  Future<void> _join() async {
    setState(() {
      _isJoining = true;
      _joinError = null;
    });
    final link = widget.link;
    try {
      final roomId = await widget.join(link.roomIdOrAlias, via: link.via);
      _closeWith(_joinedEntry(roomId));
    } on HubException catch (error) {
      if (error.isSessionEnd) return;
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
    final knockStatus = room == null
        ? OwnKnockStatus.none
        : _ownKnocks.statusOf(room);
    final statusLabel = ownKnockStatusLabel(l10n, knockStatus);
    final withdrawFailure = room == null
        ? null
        : _ownKnocks.withdrawFailureOf(room);

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  RoomPreviewHeader(
                    name: name,
                    avatarUrl: room?.avatarUrl,
                    isSpace: isSpace,
                    address: address,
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
                  if (statusLabel != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        statusLabel,
                        key: const ValueKey('room-link-knock-status'),
                        textAlign: TextAlign.center,
                        style: textTheme.bodyMedium,
                      ),
                    ),
                  if (withdrawFailure != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: InlineError(
                        hubErrorMessage(
                          l10n,
                          l10n.knockWithdrawFailed,
                          withdrawFailure,
                        ),
                      ),
                    ),
                  RoomPreviewDetails(
                    roomIdOrAlias: widget.link.roomIdOrAlias,
                    via: widget.link.via,
                    roomId: switch (room?.roomId) {
                      final roomId? when roomId.isNotEmpty => roomId,
                      _ => widget.link.roomIdOrAlias,
                    },
                    load: widget.previewRoom,
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
            child: SizedBox(
              width: double.infinity,
              child: _buildAction(l10n, room, knockStatus),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAction(
    AppLocalizations l10n,
    DiscoverRoomEntry? room,
    OwnKnockStatus knockStatus,
  ) {
    const spinner = SizedBox.square(
      dimension: 18,
      child: CircularProgressIndicator(strokeWidth: 2),
    );
    if (_isLookingUp || _isJoining) {
      return const FilledButton(onPressed: null, child: spinner);
    }
    if (room == null) {
      return FilledButton(onPressed: _join, child: Text(l10n.discoverJoin));
    }
    if (_ownKnocks.membershipOf(room) == SpaceRoomMembership.joined) {
      return FilledButton(
        onPressed: () => _closeWith(_joinedEntry(room.roomId)),
        child: Text(l10n.discoverOpen),
      );
    }
    final isBusy = _ownKnocks.isBusy(room);
    return switch (knockStatus) {
      OwnKnockStatus.pending => OutlinedButton(
        onPressed: isBusy ? null : () => unawaited(_ownKnocks.withdraw(room)),
        child: isBusy ? spinner : Text(l10n.knockWithdraw),
      ),
      OwnKnockStatus.banned => FilledButton(
        onPressed: null,
        child: Text(l10n.discoverJoin),
      ),
      OwnKnockStatus.declined => FilledButton(
        onPressed: () => unawaited(_askToJoin(room)),
        child: Text(l10n.knockAskAgain),
      ),
      OwnKnockStatus.none when room.asksToJoin => FilledButton(
        onPressed: () => unawaited(_askToJoin(room)),
        child: Text(l10n.spaceRoomAskToJoin),
      ),
      OwnKnockStatus.accepted || OwnKnockStatus.invited => FilledButton(
        onPressed: _join,
        child: Text(l10n.roomLinkAcceptInvite),
      ),
      OwnKnockStatus.none => FilledButton(
        onPressed: _join,
        child: Text(l10n.discoverJoin),
      ),
    };
  }
}
