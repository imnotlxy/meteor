import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_folders.dart';
import 'package:meteor/widgets/overflow_scroll_row.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';

/// Quick filters of the room list, applied on top of the name search.
///
/// As in Element X, the selected filters combine: a room shows when it
/// matches all of them, and picking a filter lets go of those that could
/// match no room along with it. Every filter but invites takes only joined
/// rooms, as Element X's do: an invite is answered from the list itself and
/// is no chat, room, unread message, priority or folder of the user's yet.
enum RoomListFilter {
  unread,
  mentions,
  direct,
  rooms,
  pinned,
  lowPriority,
  invites;

  bool matches(RoomSummary room) => switch (this) {
    RoomListFilter.unread => !room.isInvited && room.isUnread,
    RoomListFilter.mentions => !room.isInvited && room.unreadMentionsCount > 0,
    RoomListFilter.direct => !room.isInvited && room.isDirect,
    RoomListFilter.rooms => !room.isInvited && !room.isDirect,
    RoomListFilter.pinned =>
      !room.isInvited && room.priority == RoomPriority.favourite,
    RoomListFilter.lowPriority =>
      !room.isInvited && room.priority == RoomPriority.lowPriority,
    RoomListFilter.invites => room.isInvited,
  };

  /// Whether no room could match both this filter and [other].
  bool excludes(RoomListFilter other) => switch (this) {
    RoomListFilter.unread ||
    RoomListFilter.mentions => other == RoomListFilter.invites,
    RoomListFilter.direct =>
      other == RoomListFilter.rooms || other == RoomListFilter.invites,
    RoomListFilter.rooms =>
      other == RoomListFilter.direct || other == RoomListFilter.invites,
    RoomListFilter.pinned =>
      other == RoomListFilter.lowPriority || other == RoomListFilter.invites,
    RoomListFilter.lowPriority =>
      other == RoomListFilter.pinned || other == RoomListFilter.invites,
    RoomListFilter.invites =>
      other == RoomListFilter.unread ||
          other == RoomListFilter.mentions ||
          other == RoomListFilter.direct ||
          other == RoomListFilter.rooms ||
          other == RoomListFilter.pinned ||
          other == RoomListFilter.lowPriority,
  };

  /// Whether a custom folder can narrow the filter further: invites are in
  /// no folder.
  bool get combinesWithFolders => this != RoomListFilter.invites;

  /// Whether the chip shows how many rooms match. Unread messages, mentions
  /// and invites tell how much is waiting; how many rooms the other filters
  /// hold does not change whether picking one is worth it, so it would only
  /// be noise.
  bool get isCounted =>
      this == unread || this == mentions || this == RoomListFilter.invites;

  /// Whether [room] matches every one of [filters]; none selected shows all.
  static bool matchAll(Set<RoomListFilter> filters, RoomSummary room) =>
      filters.every((filter) => filter.matches(room));

  /// [selected] with [filter] picked or, when it was picked, let go of.
  static Set<RoomListFilter> toggle(
    Set<RoomListFilter> selected,
    RoomListFilter filter,
  ) {
    if (selected.contains(filter)) {
      return {...selected}..remove(filter);
    }
    return {...selected.where((other) => !filter.excludes(other)), filter};
  }

  /// How many of [rooms] each counted filter would show.
  static Map<RoomListFilter, int> countsOf(Iterable<RoomSummary> rooms) {
    final counted = values.where((filter) => filter.isCounted).toList();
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
}

/// Row of Material 3 filter chips under the room search bar, lined up with its
/// edges: the quick filters, then the user's custom folders and a chip to
/// start a new one. Quick filters combine with each other and with one
/// folder, see [RoomListFilter]; selecting a chip again lets go of it.
///
/// In a list too narrow for the row it scrolls, see [OverflowScrollRow], and
/// a chip that gets selected comes into view.
class RoomListFilterBar extends StatefulWidget {
  /// The quick filters in effect, none to show every room.
  final Set<RoomListFilter> selected;
  final Map<RoomListFilter, int> counts;

  /// Picks the filter or, when it is selected, lets go of it.
  final ValueChanged<RoomListFilter> onToggled;
  final List<RoomFolder> folders;
  final String? selectedFolder;
  final ValueChanged<String?> onFolderSelected;
  final ValueChanged<String> onEditFolder;
  final ValueChanged<String> onDeleteFolder;
  final VoidCallback onNewFolder;

  const RoomListFilterBar({
    super.key,
    required this.selected,
    required this.counts,
    required this.onToggled,
    this.folders = const [],
    this.selectedFolder,
    required this.onFolderSelected,
    required this.onEditFolder,
    required this.onDeleteFolder,
    required this.onNewFolder,
  });

  @override
  State<RoomListFilterBar> createState() => _RoomListFilterBarState();
}

class _RoomListFilterBarState extends State<RoomListFilterBar> {
  final GlobalKey<OverflowScrollRowState> _row = GlobalKey();
  final Map<Object, GlobalKey> _chipKeys = {};

  static Object _folderId(String name) => ('folder', name);

  GlobalKey _chipKey(Object id) => _chipKeys.putIfAbsent(id, GlobalKey.new);

  @override
  void initState() {
    super.initState();
    final folder = widget.selectedFolder;
    final shown = folder != null
        ? _folderId(folder)
        : widget.selected.firstOrNull;
    if (shown != null) {
      _revealOnceLaidOut(shown, animate: false);
    }
  }

  @override
  void didUpdateWidget(RoomListFilterBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final folder = widget.selectedFolder;
    final picked = folder != null && folder != oldWidget.selectedFolder
        ? _folderId(folder)
        : widget.selected.difference(oldWidget.selected).firstOrNull;
    if (picked != null) {
      _revealOnceLaidOut(picked);
    }
  }

  void _revealOnceLaidOut(Object id, {bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final chip = _chipKeys[id]?.currentContext;
      if (chip != null) {
        _row.currentState?.reveal(chip, animate: animate);
      }
    });
  }

  String _label(AppLocalizations l10n, RoomListFilter filter) =>
      switch (filter) {
        RoomListFilter.unread => l10n.roomListFilterUnread,
        RoomListFilter.mentions => l10n.roomListFilterMentions,
        RoomListFilter.direct => l10n.roomListFilterDirect,
        RoomListFilter.rooms => l10n.roomListFilterRooms,
        RoomListFilter.pinned => l10n.roomListFilterPinned,
        RoomListFilter.lowPriority => l10n.roomListFilterLowPriority,
        RoomListFilter.invites => l10n.roomListFilterInvites,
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
        child: OverflowScrollRow(
          key: _row,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            spacing: 8,
            children: [
              for (final filter in RoomListFilter.values)
                KeyedSubtree(
                  key: _chipKey(filter),
                  child: FilterChip(
                    key: ValueKey(filter),
                    label: Text(
                      l10n.roomListFilterLabel(
                        _label(l10n, filter),
                        widget.counts[filter] ?? 0,
                      ),
                    ),
                    selected: widget.selected.contains(filter),
                    onSelected: (_) => widget.onToggled(filter),
                  ),
                ),
              const SizedBox(height: 24, child: VerticalDivider(width: 1)),
              for (final folder in widget.folders)
                KeyedSubtree(
                  key: _chipKey(_folderId(folder.name)),
                  child: _FolderChip(
                    key: ValueKey(('folder', folder.name)),
                    folder: folder,
                    isSelected: widget.selectedFolder == folder.name,
                    onSelected: widget.onFolderSelected,
                    onEdit: () => widget.onEditFolder(folder.name),
                    onDelete: () => widget.onDeleteFolder(folder.name),
                  ),
                ),
              ActionChip(
                key: const ValueKey('newFolder'),
                avatar: const Icon(Icons.create_new_folder_outlined),
                label: Text(l10n.roomFolderNew),
                onPressed: widget.onNewFolder,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A custom folder as a filter chip. Its menu, to edit or delete the folder,
/// opens with a long press or a secondary click, and from the dropdown icon
/// the chip shows while selected, as Material 3 filter chips with a menu do.
class _FolderChip extends StatelessWidget {
  static const double _maxLabelWidth = 160;

  final RoomFolder folder;
  final bool isSelected;
  final ValueChanged<String?> onSelected;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  const _FolderChip({
    super.key,
    required this.folder,
    required this.isSelected,
    required this.onSelected,
    required this.onEdit,
    required this.onDelete,
  });

  Future<void> _showMenu(BuildContext context, RelativeRect position) async {
    final l10n = context.l10n;
    final action = await showPopDialogMenu<_FolderAction>(
      context: context,
      position: position,
      items: [
        PopDialogMenuItem(
          value: _FolderAction.edit,
          icon: Icons.edit_outlined,
          label: l10n.roomFolderEdit,
        ),
        PopDialogMenuItem(
          value: _FolderAction.delete,
          icon: Icons.delete_outline,
          label: l10n.roomFolderDelete,
          destructive: true,
        ),
      ],
    );
    switch (action) {
      case _FolderAction.edit:
        onEdit();
      case _FolderAction.delete:
        onDelete();
      case null:
        break;
    }
  }

  void _showMenuAt(BuildContext context, Offset globalPosition) {
    unawaited(
      _showMenu(
        context,
        RelativeRect.fromLTRB(
          globalPosition.dx,
          globalPosition.dy,
          globalPosition.dx,
          globalPosition.dy,
        ),
      ),
    );
  }

  /// Opens the menu under the chip, as a dropdown would.
  void _showMenuBelow(BuildContext context) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      return;
    }
    final bottomLeft = box.localToGlobal(box.size.bottomLeft(Offset.zero));
    _showMenuAt(context, bottomLeft + const Offset(0, 4));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return GestureDetector(
      onSecondaryTapDown: (details) =>
          _showMenuAt(context, details.globalPosition),
      onLongPressStart: (details) {
        HapticFeedback.mediumImpact();
        _showMenuAt(context, details.globalPosition);
      },
      child: Semantics(
        onLongPress: () => _showMenuBelow(context),
        onLongPressHint: l10n.roomFolderOptions,
        child: FilterChip(
          avatar: Icon(isSelected ? Icons.folder_open : Icons.folder_outlined),
          showCheckmark: false,
          label: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: _maxLabelWidth),
            child: Text(
              l10n.roomListFilterLabel(folder.name, folder.unreadCount),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          tooltip: folder.name,
          selected: isSelected,
          onSelected: (selected) => onSelected(selected ? folder.name : null),
          deleteIcon: isSelected ? const Icon(Icons.arrow_drop_down) : null,
          deleteButtonTooltipMessage: l10n.roomFolderOptions,
          onDeleted: isSelected ? () => _showMenuBelow(context) : null,
        ),
      ),
    );
  }
}

enum _FolderAction { edit, delete }
