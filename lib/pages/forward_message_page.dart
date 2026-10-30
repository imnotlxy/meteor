import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/forward_result.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// Opens [ForwardMessagePage] as a full-screen page on compact layouts and as
/// a large dialog on wide ones. Completes with a summary to show in a snackbar
/// once something was forwarded, or `null` if the user backed out.
Future<String?> showForwardMessagePage(
  BuildContext context, {
  required String sourceRoomId,
  String? sourceThreadRootEventId,
  String? sourceFocusedEventId,
  required List<ChatMessage> messages,
}) {
  final page = ForwardMessagePage(
    sourceRoomId: sourceRoomId,
    sourceThreadRootEventId: sourceThreadRootEventId,
    sourceFocusedEventId: sourceFocusedEventId,
    messages: messages,
  );
  if (MediaQuery.widthOf(context) < kTwoPaneBreakpoint) {
    return Navigator.of(context).push<String>(
      MaterialPageRoute(fullscreenDialog: true, builder: (_) => page),
    );
  }
  return showDialog<String>(
    context: context,
    builder: (_) => Dialog(
      clipBehavior: Clip.antiAlias,
      insetPadding: const EdgeInsets.all(32),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 760),
        child: page,
      ),
    ),
  );
}

/// Picks one or more joined chats and forwards the given messages to each of
/// them, in chronological order.
class ForwardMessagePage extends StatefulWidget {
  const ForwardMessagePage({
    super.key,
    required this.sourceRoomId,
    this.sourceThreadRootEventId,
    this.sourceFocusedEventId,
    required this.messages,
  });

  final String sourceRoomId;

  /// Set when forwarding from a thread view.
  final String? sourceThreadRootEventId;

  /// Set when forwarding from a focused timeline.
  final String? sourceFocusedEventId;
  final List<ChatMessage> messages;

  @override
  State<ForwardMessagePage> createState() => _ForwardMessagePageState();
}

class _ForwardMessagePageState extends State<ForwardMessagePage> {
  final _scaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();
  final _searchController = SearchController();
  late final StreamSubscription _roomListSubscription;
  List<RoomSummary> _rooms = const [];
  final Map<String, RoomSummary> _selectedRooms = {};
  String _query = '';
  bool _isLoading = true;
  bool _isForwarding = false;

  @override
  void initState() {
    super.initState();
    _roomListSubscription = HubEvents.roomList.listen(_applyRooms);
    _searchController.addListener(_handleQueryChanged);
    unawaited(_loadRooms());
  }

  @override
  void dispose() {
    _roomListSubscription.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadRooms() async {
    try {
      _applyRooms(await Hub.roomList());
    } on HubException {
      // Wait for the next pushed room list instead.
    }
  }

  void _applyRooms(List<RoomSummary> allRooms) {
    if (!mounted) return;
    setState(() {
      _rooms = forwardTargetRooms(allRooms);
      _isLoading = false;
    });
  }

  void _handleQueryChanged() {
    final query = _searchController.text.trim().toLowerCase();
    if (query != _query) {
      setState(() => _query = query);
    }
  }

  List<RoomSummary> get _visibleRooms => _query.isEmpty
      ? _rooms
      : _rooms
            .where((room) => room.name.toLowerCase().contains(_query))
            .toList();

  void _toggleRoom(RoomSummary room) {
    if (_isForwarding) return;
    setState(() {
      if (_selectedRooms.remove(room.id) == null) {
        _selectedRooms[room.id] = room;
      }
    });
  }

  Future<void> _forward() async {
    final eventIds = [for (final message in widget.messages) ?message.eventId];
    if (_selectedRooms.isEmpty || eventIds.isEmpty || _isForwarding) return;

    setState(() => _isForwarding = true);
    final roomNames = {
      for (final room in _selectedRooms.values) room.id: room.name,
    };
    try {
      final result = await Hub.forwardMessages(
        sourceRoomId: widget.sourceRoomId,
        sourceThreadRootEventId: widget.sourceThreadRootEventId,
        sourceFocusedEventId: widget.sourceFocusedEventId,
        sourceEventIds: eventIds,
        targetRoomIds: _selectedRooms.keys.toList(),
      );
      if (!mounted) return;
      final summary = describeForwardResult(context.l10n, result, roomNames);
      if (result.targets.any((target) => target.forwardedCount > 0)) {
        Navigator.of(context).pop(summary);
        return;
      }
      _showError(summary);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() => _isForwarding = false);
      final messenger = _scaffoldMessengerKey.currentState;
      if (messenger == null) return;
      showHubErrorSnackBarOn(
        messenger,
        context.l10n.forwardFailedGeneric,
        error,
        kind: ErrorVisibility.essential,
      );
    }
  }

  void _showError(String details) {
    setState(() => _isForwarding = false);
    final messenger = _scaffoldMessengerKey.currentState;
    if (messenger == null) return;
    showErrorSnackBarOn(
      messenger,
      context.l10n.forwardFailedGeneric,
      details: details,
      kind: ErrorVisibility.essential,
    );
  }

  @override
  Widget build(BuildContext context) {
    final visibleRooms = _visibleRooms;
    final l10n = context.l10n;
    return ScaffoldMessenger(
      key: _scaffoldMessengerKey,
      child: Scaffold(
        appBar: AppBar(
          leading: const CloseButton(),
          title: Text(l10n.forwardTitle),
        ),
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: _ForwardPreviewCard(messages: widget.messages),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SearchBar(
                controller: _searchController,
                hintText: l10n.forwardSearchHint,
                leading: const Icon(Icons.search),
                elevation: const WidgetStatePropertyAll(0),
                trailing: [
                  if (_query.isNotEmpty)
                    IconButton(
                      tooltip: l10n.clearSearch,
                      icon: const Icon(Icons.close),
                      onPressed: _searchController.clear,
                    ),
                ],
              ),
            ),
            AnimatedSize(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: _selectedRooms.isEmpty
                  ? const SizedBox(width: double.infinity, height: 12)
                  : _SelectedRoomChips(
                      rooms: _selectedRooms.values.toList(),
                      onRemove: _toggleRoom,
                    ),
            ),
            Expanded(child: _buildRoomList(context, visibleRooms)),
          ],
        ),
        floatingActionButton: _ForwardButton(
          targetCount: _selectedRooms.length,
          isForwarding: _isForwarding,
          onPressed: _forward,
        ),
      ),
    );
  }

  Widget _buildRoomList(BuildContext context, List<RoomSummary> rooms) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (rooms.isEmpty) {
      return _EmptyRoomList(isSearching: _query.isNotEmpty);
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 96),
      itemCount: rooms.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Text(
              _query.isEmpty
                  ? context.l10n.forwardRecentChats
                  : context.l10n.forwardSearchResults,
              style: Theme.of(context).textTheme.titleSmall
                  ?.copyWith(color: Theme.of(context).colorScheme.primary),
            ),
          );
        }
        final room = rooms[index - 1];
        return _ForwardTargetTile(
          room: room,
          isSelected: _selectedRooms.containsKey(room.id),
          enabled: !_isForwarding,
          onTap: () => _toggleRoom(room),
        );
      },
    );
  }
}

/// Joined chats a message can be forwarded into, most relevant first.
List<RoomSummary> forwardTargetRooms(List<RoomSummary> rooms) {
  return rooms.where((room) => !room.isInvited && !room.isSpace).toList()
    ..sort(_compareRooms);
}

int _compareRooms(RoomSummary left, RoomSummary right) {
  if (left.isPinned != right.isPinned) {
    return left.isPinned ? -1 : 1;
  }
  final leftTime = left.lastMessage?.timestamp;
  final rightTime = right.lastMessage?.timestamp;
  if (leftTime != null && rightTime != null) {
    return rightTime.compareTo(leftTime);
  }
  if (leftTime != null) return -1;
  if (rightTime != null) return 1;
  return left.name.toLowerCase().compareTo(right.name.toLowerCase());
}

/// Snackbar text for a forward result, naming the chats that failed.
String describeForwardResult(
  AppLocalizations l10n,
  ForwardMessagesResult result,
  Map<String, String> roomNames,
) {
  final targetCount = result.targets.length;
  final failed = result.failedTargets.toList();
  final skipped = result.skippedEventIds.length;
  String withSkippedNote(String summary) => skipped == 0
      ? summary
      : l10n.forwardResultWithSkipped(
          summary,
          l10n.forwardSkippedMessages(skipped),
        );

  if (failed.isEmpty) {
    final singleName = targetCount == 1
        ? roomNames[result.targets.single.roomId]
        : null;
    return withSkippedNote(
      singleName != null
          ? l10n.forwardedToChat(singleName)
          : l10n.forwardedToChats(targetCount),
    );
  }

  final failedNames = failed
      .map((target) => roomNames[target.roomId] ?? target.roomId)
      .join(l10n.forwardChatListSeparator);
  if (failed.length == targetCount) {
    final errorCode = failed.length == 1 ? failed.single.errorCode : null;
    return errorCode == null || errorCode == HubErrorCode.unknown
        ? l10n.forwardFailed(failedNames)
        : l10n.forwardFailedWithReason(
            failedNames,
            describeHubErrorCode(l10n, errorCode),
          );
  }
  return withSkippedNote(
    l10n.forwardPartiallyFailed(
      targetCount,
      targetCount - failed.length,
      failedNames,
    ),
  );
}

class _ForwardPreviewCard extends StatelessWidget {
  const _ForwardPreviewCard({required this.messages});

  final List<ChatMessage> messages;

  IconData get _icon {
    if (messages.length > 1) return Icons.library_books_outlined;
    final message = messages.first;
    if (message.hasImage) return Icons.image_outlined;
    if (message.hasAudio) {
      return message.isVoiceMessage ? Icons.mic_none : Icons.audiotrack;
    }
    if (message.hasFile) return Icons.insert_drive_file_outlined;
    if (message.hasPoll) return Icons.poll_outlined;
    return Icons.chat_bubble_outline;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final first = messages.first;
    final title = messages.length > 1
        ? l10n.forwardMessageCount(messages.length)
        : first.isMe
        ? l10n.forwardYourMessage
        : l10n.forwardMessageFrom(first.senderName);
    final preview = messages.length == 1
        ? first.previewText(l10n)
        : l10n.forwardPreviewWithSender(
            first.senderName,
            first.previewText(l10n),
          );

    return Card.filled(
      margin: EdgeInsets.zero,
      color: colorScheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: colorScheme.secondaryContainer,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(_icon, color: colorScheme.onSecondaryContainer),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: textTheme.titleSmall),
                  const SizedBox(height: 2),
                  Text(
                    preview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SelectedRoomChips extends StatelessWidget {
  const _SelectedRoomChips({required this.rooms, required this.onRemove});

  final List<RoomSummary> rooms;
  final ValueChanged<RoomSummary> onRemove;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 64,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        itemCount: rooms.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final room = rooms[index];
          return InputChip(
            avatar: Avatar(
              name: room.name,
              avatarUrl: room.avatarUrl,
              roomId: room.id,
              radius: 12,
            ),
            label: Text(room.name),
            deleteButtonTooltipMessage: context.l10n.forwardRemoveChat(
              room.name,
            ),
            onDeleted: () => onRemove(room),
          );
        },
      ),
    );
  }
}

class _ForwardTargetTile extends StatelessWidget {
  const _ForwardTargetTile({
    required this.room,
    required this.isSelected,
    required this.enabled,
    required this.onTap,
  });

  final RoomSummary room;
  final bool isSelected;
  final bool enabled;
  final VoidCallback onTap;

  String? _subtitle(AppLocalizations l10n) {
    if (room.isDirect) return l10n.forwardDirectChat;
    if (room.activeMembersCount > 0) {
      return l10n.forwardMemberCount(room.activeMembersCount);
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final subtitle = _subtitle(context.l10n);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: ListTile(
        enabled: enabled,
        selected: isSelected,
        selectedColor: colorScheme.onSecondaryContainer,
        selectedTileColor: colorScheme.secondaryContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        leading: _SelectableAvatar(room: room, isSelected: isSelected),
        title: Text(room.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: subtitle == null ? null : Text(subtitle),
        trailing: Checkbox(
          value: isSelected,
          onChanged: enabled ? (_) => onTap() : null,
        ),
        onTap: onTap,
      ),
    );
  }
}

/// Room avatar with an animated check badge, so the selection reads at a
/// glance while scanning the list.
class _SelectableAvatar extends StatelessWidget {
  const _SelectableAvatar({required this.room, required this.isSelected});

  final RoomSummary room;
  final bool isSelected;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return SizedBox.square(
      dimension: 44,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Avatar(
            name: room.name,
            avatarUrl: room.avatarUrl,
            roomId: room.id,
            presenceUserId: room.directUserId,
            radius: 22,
          ),
          PositionedDirectional(
            end: -2,
            bottom: -2,
            child: AnimatedScale(
              scale: isSelected ? 1 : 0,
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutBack,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: colorScheme.primary,
                  shape: BoxShape.circle,
                  border: Border.all(color: colorScheme.surface, width: 2),
                ),
                child: Icon(
                  Icons.check,
                  size: 12,
                  color: colorScheme.onPrimary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ForwardButton extends StatelessWidget {
  const _ForwardButton({
    required this.targetCount,
    required this.isForwarding,
    required this.onPressed,
  });

  final int targetCount;
  final bool isForwarding;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AnimatedScale(
      scale: targetCount == 0 ? 0 : 1,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      child: FloatingActionButton.extended(
        onPressed: targetCount == 0 || isForwarding ? null : onPressed,
        icon: isForwarding
            ? const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.send),
        label: Text(
          isForwarding
              ? l10n.forwardInProgress
              : l10n.forwardToChats(targetCount),
        ),
      ),
    );
  }
}

class _EmptyRoomList extends StatelessWidget {
  const _EmptyRoomList({required this.isSearching});

  final bool isSearching;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isSearching ? Icons.search_off : Icons.forum_outlined,
            size: 48,
            color: colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text(
            isSearching
                ? context.l10n.forwardNoMatchingChats
                : context.l10n.forwardNoChats,
            style: Theme.of(context).textTheme.bodyLarge
                ?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}
