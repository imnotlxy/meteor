part of 'chat_room_page.dart';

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
    return Semantics(
      button: true,
      label: context.l10n.messageReadIndicator(readers.length),
      child: Tooltip(
        message: readers.map((reader) => reader.displayName).join(', '),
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
