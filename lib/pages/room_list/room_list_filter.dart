import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_folders.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';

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
/// edges: the quick filters, then the user's custom folders and a chip to
/// start a new one. Only one chip is selected at a time; selecting it again
/// goes back to showing every room.
class RoomListFilterBar extends StatelessWidget {
  /// The quick filter in effect, [RoomListFilter.all] while a folder is.
  final RoomListFilter selected;
  final Map<RoomListFilter, int> counts;
  final ValueChanged<RoomListFilter> onSelected;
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
    required this.onSelected,
    this.folders = const [],
    this.selectedFolder,
    required this.onFolderSelected,
    required this.onEditFolder,
    required this.onDeleteFolder,
    required this.onNewFolder,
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
                  selected: selectedFolder == null && selected == filter,
                  onSelected: (isSelected) =>
                      onSelected(isSelected ? filter : RoomListFilter.all),
                ),
              const SizedBox(height: 24, child: VerticalDivider(width: 1)),
              for (final folder in folders)
                _FolderChip(
                  key: ValueKey(('folder', folder.name)),
                  folder: folder,
                  isSelected: selectedFolder == folder.name,
                  onSelected: onFolderSelected,
                  onEdit: () => onEditFolder(folder.name),
                  onDelete: () => onDeleteFolder(folder.name),
                ),
              ActionChip(
                key: const ValueKey('newFolder'),
                avatar: const Icon(Icons.create_new_folder_outlined),
                label: Text(l10n.roomFolderNew),
                onPressed: onNewFolder,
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
