import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/services/account_scope.dart';

/// What to do besides declining an invite.
class DeclineInviteChoice {
  /// The inviter to block, if the user chose to.
  final String? blockUserId;

  /// The report reason, or null when the room is not reported.
  final String? reportReason;

  const DeclineInviteChoice({this.blockUserId, this.reportReason});
}

/// Asks whether to block the inviter of [room] and whether to report the
/// room once its invite is declined. Returns null when the user cancels.
Future<DeclineInviteChoice?> showDeclineInviteDialog(
  BuildContext context,
  RoomSummary room,
) => showDialog<DeclineInviteChoice>(
  context: context,
  builder: (context) => _DeclineInviteDialog(room: room),
);

/// Carries out [choice] for the declined invite to [roomId] and tells the
/// user about any part that failed.
Future<void> applyDeclineInviteChoice(
  BuildContext context, {
  required String roomId,
  required DeclineInviteChoice choice,
}) => carryOutDeclineInviteChoice(
  context.account.hub,
  roomId: roomId,
  choice: choice,
  messenger: ScaffoldMessenger.of(context),
  l10n: context.l10n,
);

/// Carries out [choice] for the declined invite to [roomId] on [account],
/// telling [messenger] how it went. Needs no page, so it also completes after
/// the one the user confirmed it on is gone. Reports before blocking:
/// blocking makes the client reload its rooms, and the report should not
/// wait on that.
Future<void> carryOutDeclineInviteChoice(
  AccountCommands account, {
  required String roomId,
  required DeclineInviteChoice choice,
  required ScaffoldMessengerState messenger,
  required AppLocalizations l10n,
}) async {
  final reportReason = choice.reportReason;
  if (reportReason != null) {
    try {
      await account.reportRoom(roomId: roomId, reason: reportReason);
      messenger.showSnackBar(SnackBar(content: Text(l10n.roomReported)));
    } on HubException catch (error) {
      if (error.code != HubErrorCode.sessionEnded) {
        showHubErrorSnackBarOn(
          messenger,
          l10n.roomReportFailed,
          error,
          kind: ErrorVisibility.essential,
        );
      }
    }
  }

  final blockUserId = choice.blockUserId;
  if (blockUserId == null) return;
  try {
    await account.setUserIgnored(blockUserId, true);
  } on HubException catch (error) {
    showHubErrorSnackBarOn(
      messenger,
      l10n.userProfileBlockFailed,
      error,
      kind: ErrorVisibility.essential,
    );
  }
}

class _DeclineInviteDialog extends StatefulWidget {
  final RoomSummary room;

  const _DeclineInviteDialog({required this.room});

  @override
  State<_DeclineInviteDialog> createState() => _DeclineInviteDialogState();
}

class _DeclineInviteDialogState extends State<_DeclineInviteDialog> {
  final _reasonController = TextEditingController();
  late bool _block = widget.room.inviter != null;
  bool _report = false;

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  void _confirm() {
    Navigator.of(context).pop(
      DeclineInviteChoice(
        blockUserId: _block ? widget.room.inviter?.userId : null,
        reportReason: _report ? _reasonController.text.trim() : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final inviter = widget.room.inviter;

    return AlertDialog(
      title: Text(l10n.declineInviteTitle(widget.room.name)),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (inviter != null)
                CheckboxListTile(
                  value: _block,
                  onChanged: (value) => setState(() => _block = value ?? false),
                  title: Text(l10n.declineInviteBlock(inviter.displayName)),
                  subtitle: Text(
                    l10n.userProfileBlockDescription(inviter.displayName),
                  ),
                  controlAffinity: ListTileControlAffinity.leading,
                  contentPadding: EdgeInsets.zero,
                ),
              CheckboxListTile(
                value: _report,
                onChanged: (value) => setState(() => _report = value ?? false),
                title: Text(l10n.roomReport),
                subtitle: Text(l10n.roomReportExplanation),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
              ),
              if (_report)
                TextField(
                  controller: _reasonController,
                  autofocus: true,
                  maxLength: 500,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: l10n.messageReportReasonLabel,
                    hintText: l10n.roomReportReasonHint,
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: _block || _report ? _confirm : null,
          child: Text(l10n.roomTileRejectInvite),
        ),
      ],
    );
  }
}
