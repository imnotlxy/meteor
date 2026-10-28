import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/widgets/avatar.dart';

/// A room or subspace inside a space's hierarchy.
///
/// Joined rooms and every subspace are tappable; rooms the user is not in show
/// the action their join rule allows (join, request to join, accept invite).
class SpaceRoomTile extends StatelessWidget {
  final SpaceRoom room;
  final bool isSelected;
  final bool isJoinPending;
  final VoidCallback? onTap;
  final VoidCallback? onJoin;

  const SpaceRoomTile({
    super.key,
    required this.room,
    this.isSelected = false,
    this.isJoinPending = false,
    this.onTap,
    this.onJoin,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final topic = room.topic;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Material(
        color: isSelected ? colorScheme.surface : Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Avatar(
                  name: room.name,
                  avatarUrl: room.avatarUrl,
                  roomId: room.isKnownRoom ? room.roomId : null,
                  isSpace: room.isSpace,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        room.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      _RoomFacts(room: room),
                      if (topic != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          topic,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                _SpaceRoomTrailing(
                  room: room,
                  isJoinPending: isJoinPending,
                  onJoin: onJoin,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RoomFacts extends StatelessWidget {
  final SpaceRoom room;

  const _RoomFacts({required this.room});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final facts = [
      if (room.isSpace) 'Space',
      if (room.isSpace) room.childrenLabel,
      room.membersLabel,
      if (room.suggested) 'Suggested',
    ];

    return Row(
      children: [
        Icon(
          room.isSpace ? Icons.workspaces_outline : Icons.tag,
          size: 14,
          color: colorScheme.onSurfaceVariant,
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Text(
            facts.join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

class _SpaceRoomTrailing extends StatelessWidget {
  final SpaceRoom room;
  final bool isJoinPending;
  final VoidCallback? onJoin;

  const _SpaceRoomTrailing({
    required this.room,
    required this.isJoinPending,
    required this.onJoin,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (isJoinPending) {
      return const SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }

    final label = spaceRoomJoinLabel(room);
    if (label == null) {
      return room.isSpace
          ? Icon(Icons.chevron_right, color: colorScheme.onSurfaceVariant)
          : const SizedBox.shrink();
    }

    if (onJoin == null) {
      return Text(
        label,
        style: Theme.of(context).textTheme.labelLarge
            ?.copyWith(color: colorScheme.onSurfaceVariant),
      );
    }

    return FilledButton.tonal(onPressed: onJoin, child: Text(label));
  }
}

/// The label of the membership action for a room the user is not in, or null
/// when they already are.
String? spaceRoomJoinLabel(SpaceRoom room) {
  return switch (room.membership) {
    SpaceRoomMembership.joined => null,
    SpaceRoomMembership.invited => 'Accept',
    SpaceRoomMembership.knocked => 'Requested',
    SpaceRoomMembership.banned => 'Banned',
    SpaceRoomMembership.left ||
    SpaceRoomMembership.none => switch (room.joinAction) {
      SpaceJoinAction.join || SpaceJoinAction.joinOrKnock => 'Join',
      SpaceJoinAction.knock => 'Ask to join',
      SpaceJoinAction.unavailable => 'Invite only',
    },
  };
}

/// Whether [spaceRoomJoinLabel] describes something the user can act on.
bool canActOnSpaceRoomMembership(SpaceRoom room) {
  return switch (room.membership) {
    SpaceRoomMembership.invited => true,
    SpaceRoomMembership.left ||
    SpaceRoomMembership.none => room.joinAction != SpaceJoinAction.unavailable,
    _ => false,
  };
}
