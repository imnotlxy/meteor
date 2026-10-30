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

  /// Whether the chip shows how many rooms match. Unread and mention counts
  /// tell how much is waiting; the number of direct chats does not change
  /// whether picking that filter is worth it, so it would only be noise.
  bool get isCounted => this == unread || this == mentions;

  /// How many of [rooms] each counted filter would show.
  static Map<RoomListFilter, int> countsOf(Iterable<RoomSummary> rooms) {
    final counted = selectable.where((filter) => filter.isCounted).toList();
    final counts = {for (final filter in counted) filter: 0};
    for (final room in rooms) {
      for (final filter in counted) {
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

/// Row of Material 3 filter chips under the room search bar, lined up with its
/// edges. Selecting the active chip again goes back to showing every room.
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
    final theme = Theme.of(context);
    // A chip sits on a canvas Material, which would fill unselected chips
    // with the canvas color and set them off from the tinted list pane as
    // blocks; Material 3 draws an unselected filter chip as an outline only.
    return Theme(
      data: theme.copyWith(canvasColor: Colors.transparent),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            spacing: 8,
            children: [
              for (final filter in RoomListFilter.selectable)
                FilterChip(
                  key: ValueKey(filter),
                  label: Text(
                    l10n.roomListFilterLabel(
                      _label(l10n, filter),
                      counts[filter] ?? 0,
                    ),
                  ),
                  selected: selected == filter,
                  onSelected: (isSelected) =>
                      onSelected(isSelected ? filter : RoomListFilter.all),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
