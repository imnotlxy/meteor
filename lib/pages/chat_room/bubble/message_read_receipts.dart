part of 'message_bubble.dart';

/// "Read at 12:03" for the only other member of a direct chat, with the day
/// in front unless they read it today; plain "Read" when their receipt has
/// no time.
String readReceiptStatus(
  DateTime? readAt,
  DateTime now,
  AppLocalizations l10n,
) {
  if (readAt == null) {
    return l10n.messageReadNoTime;
  }
  return l10n.messageReadAt(formatReadReceiptTime(readAt, now, l10n));
}

/// Formats when a message was read, relative to [now].
String formatReadReceiptTime(
  DateTime readAt,
  DateTime now,
  AppLocalizations l10n,
) {
  final local = readAt.toLocal();
  final time = formatMessageTime(local);
  final day = DateTime(local.year, local.month, local.day);
  final today = DateTime(now.year, now.month, now.day);
  final daysAgo = today.difference(day).inDays;
  final locale = l10n.localeName;
  if (daysAgo == 0) return time;
  if (daysAgo == 1) return '${l10n.yesterday} $time';
  if (local.year == today.year) {
    return '${DateFormat.MMMd(locale).format(local)} $time';
  }
  return '${DateFormat.yMMMd(locale).format(local)} $time';
}

/// The read status the indicator spells out, or null outside a one-to-one
/// chat, where it only names the readers.
String? _directReadStatus(
  List<ReadReceiptUser> readers,
  AppLocalizations l10n,
) {
  if (readers.length != 1 || !readers.single.isSoleOtherMember) {
    return null;
  }
  return readReceiptStatus(readers.single.readAt, DateTime.now(), l10n);
}

class _ReadReceiptIndicator extends StatelessWidget {
  static const double _avatarDiameter = 18;
  static const double _avatarOverlap = 5;
  static const int _visibleAvatarCount = 3;

  final String roomId;
  final List<ReadReceiptUser> readers;
  final VoidCallback onTap;

  const _ReadReceiptIndicator({
    required this.roomId,
    required this.readers,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final visibleCount = math.min(readers.length, _visibleAvatarCount);
    final hiddenCount = readers.length - visibleCount;
    final stackWidth =
        _avatarDiameter +
        math.max(0, visibleCount - 1) * (_avatarDiameter - _avatarOverlap);
    final l10n = context.l10n;
    final directStatus = _directReadStatus(readers, l10n);
    return Semantics(
      button: true,
      label: directStatus == null
          ? l10n.messageReadIndicator(readers.length)
          : l10n.messageReadDirectIndicator(directStatus),
      child: Tooltip(
        // The label above already spells out the read time.
        excludeFromSemantics: directStatus != null,
        message:
            directStatus ??
            readers.map((reader) => reader.displayName).join(', '),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 20),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: stackWidth,
                  height: _avatarDiameter,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      for (var index = 0; index < visibleCount; index++)
                        PositionedDirectional(
                          key: ValueKey(readers[index].userId),
                          start: index * (_avatarDiameter - _avatarOverlap),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: colorScheme.surface,
                                width: 1,
                              ),
                            ),
                            child: Avatar(
                              name: readers[index].displayName,
                              avatarUrl: readers[index].avatarUrl,
                              roomId: roomId,
                              radius: 8,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (hiddenCount > 0) ...[
                  const SizedBox(width: 2),
                  _HiddenReadersCount(
                    count: hiddenCount,
                    minExtent: _avatarDiameter,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The "+N" pill after the avatars, which grows with the count and the text
/// scale instead of squeezing the number into an avatar-sized circle.
class _HiddenReadersCount extends StatelessWidget {
  final int count;
  final double minExtent;

  const _HiddenReadersCount({required this.count, required this.minExtent});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Container(
      constraints: BoxConstraints(minWidth: minExtent, minHeight: minExtent),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: colorScheme.surfaceContainerHighest,
        shape: const StadiumBorder(),
      ),
      child: Text(
        '+$count',
        style: theme.textTheme.labelSmall?.copyWith(
          color: colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

class ReadReceiptUser {
  final String userId;
  final String displayName;
  final String? avatarUrl;

  /// Set when the reader is the only other member of the room, the one case
  /// where the indicator tells when the message was read.
  final bool isSoleOtherMember;

  /// When their receipt says they read it; null if the receipt has no time.
  final DateTime? readAt;

  const ReadReceiptUser({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
    this.isSoleOtherMember = false,
    this.readAt,
  });
}
