import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/services/account_scope.dart';

/// Stands in for the composer of a room that was upgraded: nothing can be
/// sent there any more, so it explains why and leads to the room that
/// replaced it, joining that room first when the user is not in it yet.
class RoomReplacedBanner extends StatefulWidget {
  final String roomId;
  final RoomSuccessor successor;

  const RoomReplacedBanner({
    super.key,
    required this.roomId,
    required this.successor,
  });

  @override
  State<RoomReplacedBanner> createState() => _RoomReplacedBannerState();
}

class _RoomReplacedBannerState extends State<RoomReplacedBanner>
    with AccountScoped {
  bool _isJoining = false;
  HubException? _failure;

  Future<void> _openSuccessor() async {
    setState(() {
      _isJoining = true;
      _failure = null;
    });
    try {
      final successorId = await hub.joinSuccessorRoom(widget.roomId);
      if (!mounted) {
        return;
      }
      setState(() => _isJoining = false);
      MatrixLinkRouter.instance.open(MatrixRoomLink(successorId));
    } on HubException catch (error) {
      if (error.isSessionEnd) return;
      if (mounted) {
        setState(() {
          _isJoining = false;
          _failure = error.code == HubErrorCode.sessionEnded ? null : error;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;

    return Material(
      key: const ValueKey('room-replaced-banner'),
      color: colorScheme.secondaryContainer,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 12, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.move_up, color: colorScheme.onSecondaryContainer),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.roomReplacedTitle,
                          style: textTheme.titleSmall?.copyWith(
                            color: colorScheme.onSecondaryContainer,
                          ),
                        ),
                        Text(
                          l10n.roomReplacedHint,
                          style: textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSecondaryContainer,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (_failure case final failure?)
                Padding(
                  padding: const EdgeInsetsDirectional.only(start: 36, top: 6),
                  child: InlineError(
                    hubErrorMessage(l10n, l10n.roomReplacedJoinFailed, failure),
                  ),
                ),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton.icon(
                  onPressed: _isJoining ? null : _openSuccessor,
                  icon: _isJoining
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.arrow_forward),
                  label: Text(l10n.roomReplacedOpen),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
