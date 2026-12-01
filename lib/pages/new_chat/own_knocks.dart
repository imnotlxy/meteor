import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/services/account_scope.dart';

/// Where the user's own request to join a room stands.
enum OwnKnockStatus {
  /// No request is pending or was answered while this page was open.
  none,
  pending,

  /// The request was answered with an invite, which joining accepts.
  accepted,

  /// An invite this page did not see a request for; joining accepts it too.
  invited,
  declined,
  banned,
}

typedef KnockRoom = Future<KnockOutcome> Function(
  String roomIdOrAlias, {
  List<String> via,
  String? reason,
  SpaceJoinAction joinAction,
});

/// Follows the user's own requests to join the rooms a page shows, through
/// the membership changes sync reports for rooms the user is not joined to.
///
/// A room left after knocking counts as declined unless the user withdrew
/// the request here; the room's membership alone cannot tell the two apart.
class OwnKnocks extends ChangeNotifier {
  late final StreamSubscription<OwnMembershipChange> _subscription;
  final Map<String, SpaceRoomMembership> _memberships = {};
  final Set<String> _knockedRoomIds = {};
  final Set<String> _withdrawnRoomIds = {};

  /// Rooms joined since the page opened, so a room listed as knocked when it
  /// opened no longer counts as an open request once the user leaves.
  final Set<String> _joinedRoomIds = {};
  final Set<String> _busyRoomIds = {};
  final Map<String, HubException> _withdrawFailures = {};
  final Future<void> Function(String roomId) retract;

  /// Of [account], unless both [changes] and [retract] stand in for it.
  OwnKnocks({
    AccountHub? account,
    Stream<OwnMembershipChange>? changes,
    Future<void> Function(String roomId)? retract,
  }) : retract = retract ?? account?.retractKnock ?? _retractWithoutAccount {
    _subscription = (changes ?? account!.events.ownMembershipChanged).listen((
      change,
    ) {
      _memberships[change.roomId] = change.membership;
      switch (change.membership) {
        case SpaceRoomMembership.knocked:
          _knockedRoomIds.add(change.roomId);
          _withdrawnRoomIds.remove(change.roomId);
          _joinedRoomIds.remove(change.roomId);
        case SpaceRoomMembership.joined:
          _knockedRoomIds.remove(change.roomId);
          _joinedRoomIds.add(change.roomId);
        default:
      }
      notifyListeners();
    });
  }

  SpaceRoomMembership membershipOf(DiscoverRoomEntry room) =>
      _memberships[room.roomId] ?? room.membership;

  OwnKnockStatus statusOf(DiscoverRoomEntry room) {
    final wasKnocked =
        _knockedRoomIds.contains(room.roomId) ||
        (room.membership == SpaceRoomMembership.knocked &&
            !_joinedRoomIds.contains(room.roomId));
    return switch (membershipOf(room)) {
      SpaceRoomMembership.knocked => OwnKnockStatus.pending,
      SpaceRoomMembership.invited when wasKnocked => OwnKnockStatus.accepted,
      SpaceRoomMembership.invited => OwnKnockStatus.invited,
      SpaceRoomMembership.left
          when wasKnocked && !_withdrawnRoomIds.contains(room.roomId) =>
        OwnKnockStatus.declined,
      SpaceRoomMembership.banned => OwnKnockStatus.banned,
      _ => OwnKnockStatus.none,
    };
  }

  bool isBusy(DiscoverRoomEntry room) => _busyRoomIds.contains(room.roomId);

  HubException? withdrawFailureOf(DiscoverRoomEntry room) =>
      _withdrawFailures[room.roomId];

  /// Records a request sent from this page, or a room joined instead.
  void knocked(KnockOutcome outcome) {
    final roomId = outcome.roomId;
    _withdrawnRoomIds.remove(roomId);
    _withdrawFailures.remove(roomId);
    switch (outcome.outcome) {
      case JoinSpaceRoomOutcome.knocked:
        _knockedRoomIds.add(roomId);
        _memberships[roomId] = SpaceRoomMembership.knocked;
      case JoinSpaceRoomOutcome.joined:
        _knockedRoomIds.remove(roomId);
        _joinedRoomIds.add(roomId);
        _memberships[roomId] = SpaceRoomMembership.joined;
    }
    notifyListeners();
  }

  void joined(String roomId) {
    _knockedRoomIds.remove(roomId);
    _joinedRoomIds.add(roomId);
    _memberships[roomId] = SpaceRoomMembership.joined;
    notifyListeners();
  }

  Future<void> withdraw(DiscoverRoomEntry room) async {
    final roomId = room.roomId;
    if (!_busyRoomIds.add(roomId)) {
      return;
    }
    _withdrawFailures.remove(roomId);
    notifyListeners();
    try {
      await retract(roomId);
      _withdrawnRoomIds.add(roomId);
      _memberships[roomId] = SpaceRoomMembership.left;
    } on HubException catch (error) {
      if (error.isSessionEnd) {
        return;
      }
      _withdrawFailures[roomId] = error;
    }
    _busyRoomIds.remove(roomId);
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  bool _isDisposed = false;

  @override
  void dispose() {
    _isDisposed = true;
    unawaited(_subscription.cancel());
    super.dispose();
  }
}

/// Asks for an optional note to the room's members and sends the request to
/// join. Stays open while sending and explains a failure in place. Resolves
/// to the outcome, or `null` when cancelled.
Future<KnockOutcome?> showKnockDialog(
  BuildContext context, {
  required DiscoverRoomEntry room,
  required String roomIdOrAlias,
  List<String> via = const [],
  KnockRoom? knock,
}) {
  return showDialog<KnockOutcome>(
    context: context,
    barrierDismissible: false,
    builder: (context) => _KnockDialog(
      room: room,
      roomIdOrAlias: roomIdOrAlias,
      via: via,
      knock: knock ?? context.account.hub.knockRoom,
    ),
  );
}

class _KnockDialog extends StatefulWidget {
  final DiscoverRoomEntry room;
  final String roomIdOrAlias;
  final List<String> via;
  final KnockRoom knock;

  const _KnockDialog({
    required this.room,
    required this.roomIdOrAlias,
    required this.via,
    required this.knock,
  });

  @override
  State<_KnockDialog> createState() => _KnockDialogState();
}

class _KnockDialogState extends State<_KnockDialog> {
  final TextEditingController _reasonController = TextEditingController();
  bool _isSending = false;
  HubException? _error;

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    if (_isSending) return;
    setState(() {
      _isSending = true;
      _error = null;
    });
    try {
      final outcome = await widget.knock(
        widget.roomIdOrAlias,
        via: widget.via,
        reason: _reasonController.text,
        joinAction: widget.room.joinAction == SpaceJoinAction.joinOrKnock
            ? SpaceJoinAction.joinOrKnock
            : SpaceJoinAction.knock,
      );
      if (mounted) {
        Navigator.of(context).pop(outcome);
      }
    } on HubException catch (error) {
      if (!mounted) return;
      if (error.code == HubErrorCode.sessionEnded) {
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _isSending = false;
        _error = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final error = _error;

    return PopScope(
      canPop: !_isSending,
      child: AlertDialog(
        title: Text(l10n.knockDialogTitle(widget.room.name)),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(l10n.knockDialogDescription),
              const SizedBox(height: 16),
              FocusReturn(
                busy: _isSending,
                child: TextField(
                  key: const ValueKey('knock-reason'),
                  controller: _reasonController,
                  enabled: !_isSending,
                  autofocus: true,
                  maxLines: 4,
                  minLines: 1,
                  maxLength: 500,
                  decoration: InputDecoration(
                    labelText: l10n.knockDialogReason,
                    helperText: l10n.knockDialogReasonHelp,
                  ),
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 12),
                InlineError(hubErrorMessage(l10n, l10n.knockFailed, error)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _isSending ? null : () => Navigator.of(context).pop(),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: _isSending ? null : () => unawaited(_send()),
            child: _isSending
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(error == null ? l10n.knockDialogSend : l10n.retry),
          ),
        ],
      ),
    );
  }
}

/// A one-line note on where the user's request stands, for a room listed
/// without room for more.
String? ownKnockStatusLabel(AppLocalizations l10n, OwnKnockStatus status) {
  return switch (status) {
    OwnKnockStatus.none || OwnKnockStatus.invited => null,
    OwnKnockStatus.pending => l10n.knockPending,
    OwnKnockStatus.accepted => l10n.knockAccepted,
    OwnKnockStatus.declined => l10n.knockDeclined,
    OwnKnockStatus.banned => l10n.knockBanned,
  };
}

Future<void> _retractWithoutAccount(String roomId) =>
    throw StateError('OwnKnocks was given no account to retract a request in');
