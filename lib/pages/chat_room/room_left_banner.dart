import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/space.dart';

/// Stands in for the composer of a room the user is no longer in, left from
/// another session, removed or banned: the history stays readable, but
/// nothing can be sent, and this says why.
class RoomLeftBanner extends StatelessWidget {
  final SpaceRoomMembership membership;

  const RoomLeftBanner({super.key, required this.membership});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final isBanned = membership == SpaceRoomMembership.banned;

    return Material(
      key: const ValueKey('room-left-banner'),
      color: colorScheme.surfaceContainerHigh,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                isBanned ? Icons.block : Icons.logout,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isBanned ? l10n.roomBannedTitle : l10n.roomLeftTitle,
                      style: textTheme.titleSmall?.copyWith(
                        color: colorScheme.onSurface,
                      ),
                    ),
                    Text(
                      isBanned ? l10n.roomBannedHint : l10n.roomLeftHint,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
