part of 'chat_room_page.dart';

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
  List<_ReadReceiptUser> readers,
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
  final List<_ReadReceiptUser> readers;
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
    final circleCount = visibleCount + (hiddenCount > 0 ? 1 : 0);
    final stackWidth =
        _avatarDiameter +
        math.max(0, circleCount - 1) * (_avatarDiameter - _avatarOverlap);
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
          child: SizedBox(
            height: 20,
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
                      if (hiddenCount > 0)
                        PositionedDirectional(
                          start:
                              visibleCount * (_avatarDiameter - _avatarOverlap),
                          child: Container(
                            width: _avatarDiameter,
                            height: _avatarDiameter,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: colorScheme.surfaceContainerHighest,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: colorScheme.surface,
                                width: 1,
                              ),
                            ),
                            child: Text(
                              '+$hiddenCount',
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                    fontSize: 8,
                                    height: 1,
                                  ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
