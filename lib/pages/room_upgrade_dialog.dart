import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/room_upgrade_model.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_details.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/services/account_scope.dart';

/// Asks before upgrading [roomId] as [offer] describes, spelling out what an
/// upgrade does to the room and its members, and upgrades it once confirmed.
/// Returns the new room's id, or null when the user backed out.
Future<String?> showRoomUpgradeDialog(
  BuildContext context, {
  required String roomId,
  required RoomUpgradeOffer offer,
}) => showDialog<String>(
  context: context,
  builder: (context) => RoomUpgradeDialog(roomId: roomId, offer: offer),
);

/// The confirmation [showRoomUpgradeDialog] shows; a failed upgrade is
/// explained in it, ready to try again.
class RoomUpgradeDialog extends StatefulWidget {
  final String roomId;
  final RoomUpgradeOffer offer;

  const RoomUpgradeDialog({
    super.key,
    required this.roomId,
    required this.offer,
  });

  @override
  State<RoomUpgradeDialog> createState() => _RoomUpgradeDialogState();
}

class _RoomUpgradeDialogState extends State<RoomUpgradeDialog>
    with AccountScoped {
  late final RoomUpgradeModel _model;

  @override
  void initState() {
    super.initState();
    _model = RoomUpgradeModel(hub, widget.roomId)
      ..addListener(() => setState(() {}))
      ..onReport = (end, _) => Navigator.of(context).pop(end.replacementRoomId);
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final failure = _model.failure;

    return PopScope(
      canPop: !_model.isUpgrading,
      child: AlertDialog(
        title: Text(l10n.roomUpgradeTitle),
        scrollable: true,
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.roomUpgradeVersions(
                  widget.offer.currentVersion,
                  widget.offer.targetVersion,
                ),
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 12),
              Text(l10n.roomUpgradeDescription),
              MotionReveal(
                pace: RevealPace.strip,
                child: failure == null
                    ? null
                    : Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: InlineError(
                          hubErrorMessage(
                            l10n,
                            l10n.roomUpgradeFailed,
                            failure,
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _model.isUpgrading
                ? null
                : () => Navigator.of(context).pop(),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: _model.isUpgrading
                ? null
                : () => unawaited(_model.upgrade()),
            child: _model.isUpgrading
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(failure == null ? l10n.roomUpgradeConfirm : l10n.retry),
          ),
        ],
      ),
    );
  }
}
