import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/room_preview_details.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/own_membership.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/decline_invite_dialog.dart';
import 'package:meteor/services/account_scope.dart';

/// What became of an invite opened in its preview.
enum InviteAnswer { accepted, declined }

/// Bottom sheet for a pending invite: who sent it and what the room is like,
/// including its recent messages when anyone may read them, before the user
/// accepts or declines it. Declining can block the inviter and report the
/// room as well, as from the room list. The preview stores nothing, so
/// declining leaves no trace of the room.
///
/// The sheet stays with the account in front when it opens: its answers go
/// to that account, and it closes once the invite is no longer one there,
/// e.g. after it was taken up elsewhere or withdrawn.
///
/// Resolves to the answer once the server took it, or to null when the
/// sheet is closed without one.
Future<InviteAnswer?> showInvitePreviewSheet(
  BuildContext context,
  RoomSummary room, {
  RoomPreviewLoad? previewRoom,
}) {
  final account = context.account.hub;
  return showModalBottomSheet<InviteAnswer>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => _InvitePreviewSheet(
      room: room,
      account: account,
      previewRoom: previewRoom,
    ),
  );
}

class _InvitePreviewSheet extends StatefulWidget {
  final RoomSummary room;
  final AccountHub account;
  final RoomPreviewLoad? previewRoom;

  const _InvitePreviewSheet({
    required this.room,
    required this.account,
    required this.previewRoom,
  });

  @override
  State<_InvitePreviewSheet> createState() => _InvitePreviewSheetState();
}

class _InvitePreviewSheetState extends State<_InvitePreviewSheet> {
  late final OwnMembershipNotifier _membership;
  ModalRoute<Object?>? _route;
  InviteAnswer? _pending;

  /// The failed answer and why, shown in place of a snack bar.
  (InviteAnswer, HubException)? _failure;

  @override
  void initState() {
    super.initState();
    _membership = OwnMembershipNotifier(widget.room.id, account: widget.account)
      ..addListener(_closeOnceNoLongerInvited);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  @override
  void dispose() {
    _membership.dispose();
    super.dispose();
  }

  /// An answer under way decides itself how the sheet closes; an answer that
  /// failed meanwhile may have failed because the invite went.
  void _closeOnceNoLongerInvited() {
    final membership = _membership.value;
    if (_pending == null &&
        membership != null &&
        membership != SpaceRoomMembership.invited) {
      _closeWith(null);
    }
  }

  /// A dismissed sheet stays mounted during its exit animation, when popping
  /// would close whatever route is on top by then.
  void _closeWith(InviteAnswer? answer) {
    final route = _route;
    if (mounted && route != null && route.isCurrent) {
      Navigator.of(context).pop(answer);
    }
  }

  Future<void> _declineAndBlock() async {
    final choice = await showDeclineInviteDialog(context, widget.room);
    if (!mounted || choice == null) {
      return;
    }
    final account = widget.account;
    final roomId = widget.room.id;
    final messenger = ScaffoldMessenger.of(context);
    final l10n = context.l10n;
    await _answer(InviteAnswer.declined, () async {
      await account.rejectRoomInvite(roomId);
      // Confirmed with the decline, so it goes on without the sheet.
      unawaited(
        carryOutDeclineInviteChoice(
          account,
          roomId: roomId,
          choice: choice,
          messenger: messenger,
          l10n: l10n,
        ),
      );
    });
  }

  Future<void> _answer(
    InviteAnswer answer,
    Future<void> Function() action,
  ) async {
    setState(() {
      _pending = answer;
      _failure = null;
    });
    try {
      await action();
    } on HubException catch (error) {
      if (error.isSessionEnd) return;
      if (mounted) {
        setState(() {
          _pending = null;
          _failure = (answer, error);
        });
        _closeOnceNoLongerInvited();
      }
      return;
    }
    _closeWith(answer);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final room = widget.room;
    final inviter = room.inviter;
    final address = room.aliases.firstOrNull;
    final inviterServer = inviter?.userId.split(':').skip(1).join(':');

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
                  if (inviter != null) _InvitedBy(inviter: inviter),
                  RoomPreviewHeader(
                    name: room.name,
                    avatarUrl: room.avatarUrl,
                    isSpace: room.isSpace,
                    address: address == room.name ? null : address,
                  ),
                  RoomPreviewDetails(
                    roomIdOrAlias: room.id,
                    roomId: room.id,
                    via: [
                      if (inviterServer != null && inviterServer.isNotEmpty)
                        inviterServer,
                    ],
                    load: widget.previewRoom,
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
            child: _InviteAnswers(
              pending: _pending,
              failure: _failure,
              onAnswer: (answer) => _answer(answer, switch (answer) {
                InviteAnswer.accepted => () => widget.account.acceptRoomInvite(
                  widget.room.id,
                ),
                InviteAnswer.declined => () => widget.account.rejectRoomInvite(
                  widget.room.id,
                ),
              }),
              onDeclineAndBlock: _declineAndBlock,
              failureMessage: (answer, error) =>
                  hubErrorMessage(l10n, switch (answer) {
                    InviteAnswer.accepted => l10n.roomListAcceptInviteFailed,
                    InviteAnswer.declined => l10n.roomListRejectInviteFailed,
                  }, error),
            ),
          ),
        ],
      ),
    );
  }
}

/// Who sent the invite, above the room it is to.
class _InvitedBy extends StatelessWidget {
  final Inviter inviter;

  const _InvitedBy({required this.inviter});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Row(
        key: const ValueKey('invite-preview-inviter'),
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Avatar(
            name: inviter.displayName,
            avatarUrl: inviter.avatarUrl,
            radius: 16,
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  context.l10n.invitePreviewInvitedBy(inviter.displayName),
                  style: textTheme.titleSmall,
                  overflow: TextOverflow.ellipsis,
                ),
                if (inviter.displayName != inviter.userId)
                  Text(
                    inviter.userId,
                    style: textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Accepting and declining, declining with blocking or reporting too, and
/// why the last answer failed.
class _InviteAnswers extends StatelessWidget {
  final InviteAnswer? pending;
  final (InviteAnswer, HubException)? failure;
  final ValueChanged<InviteAnswer> onAnswer;
  final VoidCallback onDeclineAndBlock;
  final String Function(InviteAnswer, HubException) failureMessage;

  const _InviteAnswers({
    required this.pending,
    required this.failure,
    required this.onAnswer,
    required this.onDeclineAndBlock,
    required this.failureMessage,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final failure = this.failure;
    final isBusy = pending != null;
    const spinner = SizedBox.square(
      dimension: 18,
      child: CircularProgressIndicator(strokeWidth: 2),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (failure != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              failureMessage(failure.$1, failure.$2),
              key: const ValueKey('invite-preview-failure'),
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(color: colorScheme.error),
            ),
          ),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: isBusy
                    ? null
                    : () => onAnswer(InviteAnswer.declined),
                child: pending == InviteAnswer.declined
                    ? spinner
                    : Text(l10n.roomTileRejectInvite),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton(
                onPressed: isBusy
                    ? null
                    : () => onAnswer(InviteAnswer.accepted),
                child: pending == InviteAnswer.accepted
                    ? spinner
                    : Text(l10n.roomLinkAcceptInvite),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        TextButton(
          onPressed: isBusy ? null : onDeclineAndBlock,
          child: Text(l10n.roomTileDeclineAndBlock),
        ),
      ],
    );
  }
}
