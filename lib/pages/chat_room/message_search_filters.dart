import 'dart:async';

import 'package:intl/intl.dart' show DateFormat, NumberFormat;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/pages/chat_room/message_search_sender_picker.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/menu_icon_button.dart';
import 'package:meteor/widgets/close_menu_on_back.dart';

export 'package:meteor/pages/chat_room/message_search_sender_picker.dart'
    show RoomMembersLoader;

/// The message search scope: how far back to look and the sender, date and
/// type filters, each shown as a chip that names its current value and can
/// be removed on its own, plus a way to clear all filters at once.
class MessageSearchFilterBar extends StatelessWidget {
  /// The room whose members the sender filter offers, loaded by
  /// [loadMembers]. A search across rooms gives [senders] instead.
  final String? roomId;
  final MessageSearchFilter filter;
  final int searchBackwardsLimit;
  final List<int> searchBackwardsLimitOptions;

  /// Off for a search that has no limit to how far back it looks: one the
  /// homeserver or an index ran.
  final bool showsSearchBackwardsLimit;
  final ValueChanged<int>? onSearchBackwardsLimitSelected;
  final ValueChanged<MessageSearchFilter> onFilterChanged;
  final RoomMembersLoader? loadMembers;
  final MessageSearchSenders? senders;

  const MessageSearchFilterBar({
    super.key,
    this.roomId,
    required this.filter,
    this.searchBackwardsLimit = 0,
    this.searchBackwardsLimitOptions = const [],
    this.showsSearchBackwardsLimit = true,
    this.onSearchBackwardsLimitSelected,
    required this.onFilterChanged,
    this.loadMembers,
    this.senders,
  }) : assert((roomId == null) == (loadMembers == null)),
       assert((roomId == null) != (senders == null)),
       assert(
         !showsSearchBackwardsLimit || onSearchBackwardsLimitSelected != null,
       );

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    // Lined up under the search bar, which is no wider than this.
    return Material(
      color: colorScheme.surface,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 800),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(4, 4, 4, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (onSearchBackwardsLimitSelected case final onSelected?
                      when showsSearchBackwardsLimit)
                    _LookBackMenu(
                      selectedLimit: searchBackwardsLimit,
                      options: searchBackwardsLimitOptions,
                      onSelected: onSelected,
                    ),
                  ListenableBuilder(
                    listenable: senders?.changes ?? Listenable.merge(const []),
                    builder: (context, _) => _buildSenderChip(context, l10n),
                  ),
                  _FilterChipButton(
                    icon: Icons.calendar_today_outlined,
                    label: filter.hasDateRange
                        ? _formatDayRange(
                            l10n,
                            filter.firstDay!,
                            filter.lastDay!,
                          )
                        : l10n.messageSearchFilterDate,
                    isActive: filter.hasDateRange,
                    onPressed: () => unawaited(_pickDateRange(context)),
                    onRemoved: () =>
                        onFilterChanged(filter.withDateRange(null, null)),
                  ),
                  _KindMenu(
                    kinds: filter.kinds,
                    onChanged: (kinds) =>
                        onFilterChanged(filter.copyWith(kinds: kinds)),
                  ),
                  if (!filter.isEmpty)
                    TextButton.icon(
                      icon: const Icon(Icons.filter_alt_off_outlined, size: 18),
                      label: Text(l10n.messageSearchClearFilters),
                      onPressed: () =>
                          onFilterChanged(MessageSearchFilter.none),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSenderChip(BuildContext context, AppLocalizations l10n) {
    final shown = [
      for (final sender in filter.senders) senders?.shown(sender) ?? sender,
    ];
    return _FilterChipButton(
      icon: Icons.person_outline,
      avatar: switch (shown) {
        [final sender] => Avatar(
          name: sender.displayName,
          avatarUrl: sender.avatarUrl,
          roomId: roomId,
          radius: 9,
        ),
        _ => null,
      },
      label: shown.isEmpty
          ? l10n.messageSearchFilterSender
          : _summary(l10n, [for (final sender in shown) sender.displayName]),
      isActive: shown.isNotEmpty,
      onPressed: () => unawaited(_pickSenders(context)),
      onRemoved: () => onFilterChanged(filter.copyWith(senders: [])),
    );
  }

  Future<void> _pickSenders(BuildContext context) async {
    final picked = await showMessageSearchSenderPicker(
      context,
      senders: switch ((senders, roomId, loadMembers)) {
        (final senders?, _, _) => senders,
        (_, final roomId?, final loadMembers?) => MessageSearchSenders.ofRoom(
          roomId,
          loadMembers,
        ),
        _ => throw StateError('A sender filter needs people to offer'),
      },
      initialSelection: filter.senders,
    );
    if (picked != null) {
      onFilterChanged(filter.copyWith(senders: picked));
    }
  }

  Future<void> _pickDateRange(BuildContext context) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final firstDay = filter.firstDay;
    final lastDay = filter.lastDay;
    final range = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2000),
      lastDate: today,
      initialDateRange: firstDay != null && lastDay != null
          ? DateTimeRange(start: firstDay, end: lastDay)
          : null,
    );
    if (range != null) {
      onFilterChanged(filter.withDateRange(range.start, range.end));
    }
  }
}

String _summary(AppLocalizations l10n, List<String> values) {
  return values.length == 1
      ? values.single
      : l10n.messageSearchFilterSummary(values.first, values.length - 1);
}

String _formatDayRange(AppLocalizations l10n, DateTime first, DateTime last) {
  final now = DateTime.now();
  final format = first.year == now.year && last.year == now.year
      ? DateFormat.MMMd(l10n.localeName)
      : DateFormat.yMMMd(l10n.localeName);
  if (DateUtils.isSameDay(first, last)) {
    return format.format(first);
  }
  return '${format.format(first)} – ${format.format(last)}';
}

String messageContentKindLabel(AppLocalizations l10n, MessageContentKind kind) {
  return switch (kind) {
    MessageContentKind.text => l10n.messageSearchKindText,
    MessageContentKind.image => l10n.messageSearchKindImage,
    MessageContentKind.video => l10n.messageSearchKindVideo,
    MessageContentKind.file => l10n.messageSearchKindFile,
    MessageContentKind.voice => l10n.messageSearchKindVoice,
  };
}

class _FilterChipButton extends StatelessWidget {
  final IconData icon;

  /// Shown in place of [icon]: the one person a sender filter is set to.
  final Widget? avatar;
  final String label;
  final bool isActive;
  final VoidCallback onPressed;
  final VoidCallback onRemoved;

  const _FilterChipButton({
    required this.icon,
    this.avatar,
    required this.label,
    required this.isActive,
    required this.onPressed,
    required this.onRemoved,
  });

  @override
  Widget build(BuildContext context) {
    return FilterChip(
      avatar: avatar ?? Icon(icon, size: 18),
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 200),
        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      selected: isActive,
      showCheckmark: false,
      onSelected: (_) => onPressed(),
      onDeleted: isActive ? onRemoved : null,
      deleteButtonTooltipMessage: context.l10n.messageSearchFilterRemove,
    );
  }
}

/// A menu rather than a dialog: kinds toggle in place, several at a time.
class _KindMenu extends StatelessWidget {
  final Set<MessageContentKind> kinds;
  final ValueChanged<Set<MessageContentKind>> onChanged;

  const _KindMenu({required this.kinds, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final selected = [
      for (final kind in MessageContentKind.values)
        if (kinds.contains(kind)) messageContentKindLabel(l10n, kind),
    ];

    return MenuAnchor(
      menuChildren: [
        for (final kind in MessageContentKind.values)
          CheckboxMenuButton(
            value: kinds.contains(kind),
            closeOnActivate: false,
            onChanged: (checked) => onChanged(
              checked ?? false ? {...kinds, kind} : ({...kinds}..remove(kind)),
            ),
            child: Text(messageContentKindLabel(l10n, kind)),
          ),
      ],
      builder: (context, controller, child) => CloseMenuOnBack(
        child: _FilterChipButton(
          icon: Icons.category_outlined,
          label: selected.isEmpty
              ? l10n.messageSearchFilterType
              : _summary(l10n, selected),
          isActive: selected.isNotEmpty,
          onPressed: () =>
              controller.isOpen ? controller.close() : controller.open(),
          onRemoved: () => onChanged(const {}),
        ),
      ),
    );
  }
}

class _LookBackMenu extends StatelessWidget {
  final int selectedLimit;
  final List<int> options;
  final ValueChanged<int> onSelected;

  const _LookBackMenu({
    required this.selectedLimit,
    required this.options,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return MenuAnchor(
      menuChildren: [
        for (final option in options)
          SelectableMenuItem(
            selected: option == selectedLimit,
            onPressed: () => onSelected(option),
            child: Text(_formatBackwardsLimit(l10n, option)),
          ),
      ],
      builder: (context, controller, child) => CloseMenuOnBack(
        child: Tooltip(
          message: l10n.messageSearchRange,
          child: InkWell(onTap: () => toggleMenu(controller), child: child),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.history, size: 18, color: colorScheme.onSurfaceVariant),
            const SizedBox(width: 6),
            Text(
              l10n.messageSearchLookBack(
                _formatBackwardsLimit(l10n, selectedLimit),
              ),
              style: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
            const SizedBox(width: 2),
            Icon(Icons.arrow_drop_down, color: colorScheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

String _formatBackwardsLimit(AppLocalizations l10n, int value) {
  return l10n.messageSearchMessageCount(
    NumberFormat.compact(locale: l10n.localeName).format(value),
  );
}
