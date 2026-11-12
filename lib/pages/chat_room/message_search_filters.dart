import 'dart:async';

import 'package:intl/intl.dart' show DateFormat, NumberFormat;
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/menu_icon_button.dart';

typedef RoomMembersLoader = Future<List<RoomMember>> Function(String roomId);

/// The message search scope: how far back to look and the sender, date and
/// type filters, each shown as a chip that names its current value and can
/// be removed on its own, plus a way to clear all filters at once.
class MessageSearchFilterBar extends StatelessWidget {
  /// The room whose members the sender filter offers. Without one there is
  /// no sender filter: a search across rooms has no one list of senders.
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
  }) : assert((roomId == null) == (loadMembers == null)),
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
                  if ((roomId, loadMembers) case (
                    final roomId?,
                    final loadMembers?,
                  ))
                    _FilterChipButton(
                      icon: Icons.person_outline,
                      label: filter.senders.isEmpty
                          ? l10n.messageSearchFilterSender
                          : _summary(l10n, [
                              for (final sender in filter.senders)
                                sender.displayName,
                            ]),
                      isActive: filter.senders.isNotEmpty,
                      onPressed: () =>
                          unawaited(_pickSenders(context, roomId, loadMembers)),
                      onRemoved: () =>
                          onFilterChanged(filter.copyWith(senders: [])),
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

  Future<void> _pickSenders(
    BuildContext context,
    String roomId,
    RoomMembersLoader loadMembers,
  ) async {
    final senders = await showDialog<List<RoomMember>>(
      context: context,
      builder: (context) => MessageSearchSenderPicker(
        roomId: roomId,
        initialSelection: filter.senders,
        loadMembers: loadMembers,
      ),
    );
    if (senders != null) {
      onFilterChanged(filter.copyWith(senders: senders));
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
  final String label;
  final bool isActive;
  final VoidCallback onPressed;
  final VoidCallback onRemoved;

  const _FilterChipButton({
    required this.icon,
    required this.label,
    required this.isActive,
    required this.onPressed,
    required this.onRemoved,
  });

  @override
  Widget build(BuildContext context) {
    return FilterChip(
      avatar: Icon(icon, size: 18),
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
      builder: (context, controller, child) => _FilterChipButton(
        icon: Icons.category_outlined,
        label: selected.isEmpty
            ? l10n.messageSearchFilterType
            : _summary(l10n, selected),
        isActive: selected.isNotEmpty,
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
        onRemoved: () => onChanged(const {}),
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
      builder: (context, controller, child) => Tooltip(
        message: l10n.messageSearchRange,
        child: InkWell(onTap: () => toggleMenu(controller), child: child),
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

/// Picks any number of the room's members, searchable by name or user id.
/// Pops the selection, or nothing when cancelled.
///
/// Members who left or were banned stay pickable: their messages remain.
class MessageSearchSenderPicker extends StatefulWidget {
  final String roomId;
  final List<RoomMember> initialSelection;
  final RoomMembersLoader loadMembers;

  const MessageSearchSenderPicker({
    super.key,
    required this.roomId,
    required this.initialSelection,
    required this.loadMembers,
  });

  @override
  State<MessageSearchSenderPicker> createState() =>
      _MessageSearchSenderPickerState();
}

class _MessageSearchSenderPickerState extends State<MessageSearchSenderPicker> {
  late Future<List<RoomMember>> _members;
  late final Map<String, RoomMember> _selected = {
    for (final member in widget.initialSelection) member.userId: member,
  };
  String _search = '';

  @override
  void initState() {
    super.initState();
    _members = _loadMembers();
  }

  Future<List<RoomMember>> _loadMembers() async {
    final members = await widget.loadMembers(widget.roomId);
    return [
      for (final member in members)
        if (member.membership != RoomMemberMembership.invited) member,
    ]..sort((a, b) {
      final byMembership = _membershipOrder(a).compareTo(_membershipOrder(b));
      return byMembership != 0
          ? byMembership
          : a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
    });
  }

  static int _membershipOrder(RoomMember member) =>
      member.membership == RoomMemberMembership.joined ? 0 : 1;

  bool _matchesSearch(RoomMember member) {
    final search = _search.trim().toLowerCase();
    return search.isEmpty ||
        member.displayName.toLowerCase().contains(search) ||
        member.userId.toLowerCase().contains(search);
  }

  void _toggle(RoomMember member) {
    setState(() {
      if (_selected.remove(member.userId) == null) {
        _selected[member.userId] = member;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return AlertDialog(
      title: Text(l10n.messageSearchSenderPickerTitle),
      contentPadding: const EdgeInsets.fromLTRB(0, 16, 0, 0),
      content: SizedBox(
        width: 400,
        height: 420,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                autofocus: true,
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: l10n.messageSearchSenderPickerSearch,
                ),
                onChanged: (value) => setState(() => _search = value),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: FutureBuilder<List<RoomMember>>(
                future: _members,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return _SenderPickerError(
                      onRetry: () => setState(() => _members = _loadMembers()),
                    );
                  }
                  final members = snapshot.data;
                  if (members == null) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  return _SenderList(
                    roomId: widget.roomId,
                    members: members.where(_matchesSearch).toList(),
                    selectedIds: _selected.keys.toSet(),
                    onToggle: _toggle,
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_selected.values.toList()),
          child: Text(l10n.messageSearchSenderPickerApply),
        ),
      ],
    );
  }
}

class _SenderList extends StatelessWidget {
  final String roomId;
  final List<RoomMember> members;
  final Set<String> selectedIds;
  final ValueChanged<RoomMember> onToggle;

  const _SenderList({
    required this.roomId,
    required this.members,
    required this.selectedIds,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    if (members.isEmpty) {
      return Center(
        child: Text(
          context.l10n.messageSearchSenderPickerEmpty,
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.builder(
      itemCount: members.length,
      itemBuilder: (context, index) {
        final member = members[index];
        return CheckboxListTile(
          value: selectedIds.contains(member.userId),
          onChanged: (_) => onToggle(member),
          secondary: Avatar(
            name: member.displayName,
            avatarUrl: member.avatarUrl,
            roomId: roomId,
            radius: 16,
          ),
          title: Text(
            member.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            member.userId,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        );
      },
    );
  }
}

class _SenderPickerError extends StatelessWidget {
  final VoidCallback onRetry;

  const _SenderPickerError({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            context.l10n.messageSearchSenderPickerFailed,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: colorScheme.error),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            icon: const Icon(Icons.refresh),
            label: Text(context.l10n.retry),
            onPressed: onRetry,
          ),
        ],
      ),
    );
  }
}
