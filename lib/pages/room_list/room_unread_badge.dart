import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_presence.dart';

/// What a room has unread, wherever rooms are listed: '@' for mentions,
/// otherwise the count up to 99+, and a plain dot for a room only marked as
/// unread, which has no count to show.
///
/// The badge grows in when the room gets something unread and shrinks away
/// once it is read; a count that changes while it shows is simply replaced,
/// so a sync that brings many messages at once does not set it moving again.
class RoomUnreadBadge extends StatelessWidget {
  final RoomSummary room;

  /// The space before the badge, which leaves with it.
  final double leadingGap;

  const RoomUnreadBadge({super.key, required this.room, this.leadingGap = 0});

  static bool isShownFor(RoomSummary room) =>
      room.unreadCount > 0 || room.isMarkedUnread;

  @override
  Widget build(BuildContext context) {
    final motion = Motion.of(context);
    return MotionPresence(
      // Another room's badge in the same place is not this one leaving.
      key: ValueKey(room.id),
      enter: motion.short3,
      exit: motion.short2,
      hiddenScale: 0.6,
      child: isShownFor(room)
          ? Padding(
              padding: EdgeInsetsDirectional.only(start: leadingGap),
              child: _Badge(room: room),
            )
          : null,
    );
  }
}

class _Badge extends StatelessWidget {
  final RoomSummary room;

  const _Badge({required this.room});

  @override
  Widget build(BuildContext context) {
    if (room.unreadCount > 0) {
      return UnreadCountBadge(
        count: room.unreadCount,
        mentionsCount: room.unreadMentionsCount,
      );
    }
    return Semantics(
      label: context.l10n.roomTileMarkedUnread,
      child: Badge(
        key: const ValueKey('roomTileMarkedUnreadDot'),
        backgroundColor: Theme.of(context).colorScheme.primary,
      ),
    );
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
