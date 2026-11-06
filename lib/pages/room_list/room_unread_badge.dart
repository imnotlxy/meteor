import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';

/// What a room has unread, wherever rooms are listed: '@' for mentions,
/// otherwise the count up to 99+, and a plain dot for a room only marked as
/// unread, which has no count to show.
class RoomUnreadBadge extends StatelessWidget {
  final RoomSummary room;

  const RoomUnreadBadge({super.key, required this.room});

  static bool isShownFor(RoomSummary room) =>
      room.unreadCount > 0 || room.isMarkedUnread;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (room.unreadCount > 0) {
      return UnreadCountBadge(
        count: room.unreadCount,
        mentionsCount: room.unreadMentionsCount,
      );
    }
    if (room.isMarkedUnread) {
      return Semantics(
        label: context.l10n.roomTileMarkedUnread,
        child: Badge(
          key: const ValueKey('roomTileMarkedUnreadDot'),
          backgroundColor: colorScheme.primary,
        ),
      );
    }
    return const SizedBox.shrink();
  }
}

/// '@' when a mention waits, otherwise the count up to 99+.
class UnreadCountBadge extends StatelessWidget {
  static const _maxCount = 99;

  final int count;
  final int mentionsCount;

  const UnreadCountBadge({
    super.key,
    required this.count,
    required this.mentionsCount,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Badge(
      label: Text(mentionsCount > 0 ? '@' : _countLabel),
      backgroundColor: colorScheme.primary,
      textColor: colorScheme.onPrimary,
    );
  }

  String get _countLabel => count > _maxCount ? '$_maxCount+' : '$count';
}
