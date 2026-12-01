import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/services/account_scope.dart';

/// What the user chose in a room report that went through.
class ReportRoomOutcome {
  /// Whether the user also asked to leave the room.
  final bool leave;

  const ReportRoomOutcome({required this.leave});
}

/// Asks why [roomName] is being reported, and with [offerLeave] whether to
/// leave it as well, and sends the report to the homeserver administrators.
///
/// Returns null when the user cancels or the report fails; a failure has
/// already been shown. Leaving is up to the caller, which knows which routes
/// and list entries go away with the room.
Future<ReportRoomOutcome?> reportRoom(
  BuildContext context, {
  required String roomId,
  required String roomName,
  bool offerLeave = false,
}) async {
  final result = await showDialog<_ReportRoomResult>(
    context: context,
    builder: (context) => _ReportRoomDialog(
      roomId: roomId,
      roomName: roomName,
      offerLeave: offerLeave,
    ),
  );
  if (result == null || !context.mounted) return null;

  final error = result.error;
  if (error != null) {
    if (error.code != HubErrorCode.sessionEnded) {
      showHubErrorSnackBar(
        context,
        context.l10n.roomReportFailed,
        error,
        kind: ErrorVisibility.essential,
      );
    }
    return null;
  }
  ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(context.l10n.roomReported)));
  return ReportRoomOutcome(leave: result.leave);
}

class _ReportRoomResult {
  final bool leave;
  final HubException? error;

  const _ReportRoomResult({required this.leave, this.error});
}

/// Stays open while the report is sent: servers may delay their answer on
/// purpose, and the user should not think nothing happened.
class _ReportRoomDialog extends StatefulWidget {
  final String roomId;
  final String roomName;
  final bool offerLeave;

  const _ReportRoomDialog({
    required this.roomId,
    required this.roomName,
    required this.offerLeave,
  });

  @override
  State<_ReportRoomDialog> createState() => _ReportRoomDialogState();
}

class _ReportRoomDialogState extends State<_ReportRoomDialog>
    with AccountScoped {
  final _reasonController = TextEditingController();
  bool _leave = false;
  bool _isSending = false;

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    setState(() => _isSending = true);
    HubException? error;
    try {
      await hub.reportRoom(
        roomId: widget.roomId,
        reason: _reasonController.text.trim(),
      );
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    Navigator.of(context).pop(_ReportRoomResult(leave: _leave, error: error));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return PopScope(
      canPop: !_isSending,
      child: AlertDialog(
        title: Text(l10n.roomReportTitle(widget.roomName)),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.roomReportExplanation),
              const SizedBox(height: 16),
              FocusReturn(
                busy: _isSending,
                child: TextField(
                  controller: _reasonController,
                  enabled: !_isSending,
                  autofocus: true,
                  maxLength: 500,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: l10n.messageReportReasonLabel,
                    hintText: l10n.roomReportReasonHint,
                  ),
                ),
              ),
              if (widget.offerLeave)
                CheckboxListTile(
                  value: _leave,
                  onChanged: _isSending
                      ? null
                      : (value) => setState(() => _leave = value ?? false),
                  title: Text(l10n.roomReportAlsoLeave),
                  controlAffinity: ListTileControlAffinity.leading,
                  contentPadding: EdgeInsets.zero,
                ),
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
                : Text(l10n.messageReportConfirm),
          ),
        ],
      ),
    );
  }
}
