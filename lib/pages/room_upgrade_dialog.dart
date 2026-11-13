import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_details.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/motion_reveal.dart';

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

class _RoomUpgradeDialogState extends State<RoomUpgradeDialog> {
  bool _isUpgrading = false;
  HubException? _failure;

  Future<void> _upgrade() async {
    setState(() {
      _isUpgrading = true;
      _failure = null;
    });
    try {
      final replacementRoomId = await Hub.upgradeRoom(widget.roomId);
      if (mounted) {
        Navigator.of(context).pop(replacementRoomId);
      }
    } on HubException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.code == HubErrorCode.sessionEnded) {
        // A signed out session is already leaving for the login page.
        Navigator.of(context).pop();
        return;
      }
      setState(() {
        _isUpgrading = false;
        _failure = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final failure = _failure;

    return PopScope(
      canPop: !_isUpgrading,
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
            onPressed: _isUpgrading ? null : () => Navigator.of(context).pop(),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: _isUpgrading ? null : () => unawaited(_upgrade()),
            child: _isUpgrading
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
