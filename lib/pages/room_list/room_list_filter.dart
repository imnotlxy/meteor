import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';

/// Quick filters of the room list, applied on top of the name search.
///
/// Invites stay out of the unread filters: they are answered from the list
/// itself and carry no unread messages of their own.
enum RoomListFilter {
  all,
  unread,
  mentions,
  direct;

  bool matches(RoomSummary room) => switch (this) {
    RoomListFilter.all => true,
    RoomListFilter.unread => !room.isInvited && room.isUnread,
    RoomListFilter.mentions => !room.isInvited && room.unreadMentionsCount > 0,
    RoomListFilter.direct => room.isDirect,
  };

  /// How many of [rooms] each selectable filter would show.
  static Map<RoomListFilter, int> countsOf(Iterable<RoomSummary> rooms) {
    final counts = {for (final filter in selectable) filter: 0};
    for (final room in rooms) {
      for (final filter in selectable) {
        if (filter.matches(room)) {
          counts[filter] = counts[filter]! + 1;
        }
      }
    }
    return counts;
  }

  static const selectable = [
    RoomListFilter.unread,
    RoomListFilter.mentions,
    RoomListFilter.direct,
  ];
}

/// Row of filter chips under the room search bar. Selecting the active chip
/// again goes back to showing every room.
class RoomListFilterBar extends StatelessWidget {
  final RoomListFilter selected;
  final Map<RoomListFilter, int> counts;
  final ValueChanged<RoomListFilter> onSelected;

  const RoomListFilterBar({
    super.key,
    required this.selected,
    required this.counts,
    required this.onSelected,
  });

  String _label(AppLocalizations l10n, RoomListFilter filter) =>
      switch (filter) {
        RoomListFilter.all => '',
        RoomListFilter.unread => l10n.roomListFilterUnread,
        RoomListFilter.mentions => l10n.roomListFilterMentions,
        RoomListFilter.direct => l10n.roomListFilterDirect,
      };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
        child: Row(
          children: [
            for (final filter in RoomListFilter.selectable) ...[
              if (filter != RoomListFilter.selectable.first)
                const SizedBox(width: 8),
              FilterChip(
                key: ValueKey(filter),
                label: Text(
                  l10n.roomListFilterLabel(
                    _label(l10n, filter),
                    counts[filter] ?? 0,
                  ),
                ),
                selected: selected == filter,
                showCheckmark: false,
                onSelected: (isSelected) =>
                    onSelected(isSelected ? filter : RoomListFilter.all),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
