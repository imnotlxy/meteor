import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';

/// A list tile widget that displays a summary of a Matrix room.
///
/// It shows the room avatar, name, last message, timestamp, and unread indicators.
/// Supports a context menu for pinning, marking two-person rooms as direct
/// messages, and leaving rooms.
class RoomTile extends StatelessWidget {
  final RoomSummary room;
  final VoidCallback onPinToggle;
  final VoidCallback? onDirectToggle;
  final VoidCallback? onTap;
  final VoidCallback? onAcceptInvite;
  final VoidCallback? onRejectInvite;
  final VoidCallback? onLeaveRoom;
  final bool isInviteActionPending;
  final bool isLeaveRoomPending;
  final bool isPinActionPending;
  final bool isDirectActionPending;

  const RoomTile({
    super.key,
    required this.room,
    required this.onPinToggle,
    this.onDirectToggle,
    this.onTap,
    this.onAcceptInvite,
    this.onRejectInvite,
    this.onLeaveRoom,
    this.isInviteActionPending = false,
    this.isLeaveRoomPending = false,
    this.isPinActionPending = false,
    this.isDirectActionPending = false,
  });

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: room.isInvited
          ? _InviteContent(
              room: room,
              onAcceptInvite: onAcceptInvite,
              onRejectInvite: onRejectInvite,
              isInviteActionPending: isInviteActionPending,
            )
          : Row(
              children: [
                Avatar(
                  name: room.name,
                  avatarUrl: room.avatarUrl,
                  roomId: room.id,
                  presenceState: room.presenceState,
                ),
                const SizedBox(width: 12),
                Expanded(child: _Content(room: room)),
                const SizedBox(width: 8),
                _Trailing(room: room),
              ],
            ),
    );

    if (room.isInvited) {
      return InkWell(onTap: onTap, child: content);
    }

    return ContextMenuRegion(
      onPinToggle: onPinToggle,
      onDirectToggle: room.canToggleDirect ? onDirectToggle : null,
      onLeaveRoom: onLeaveRoom,
      isPinned: room.isPinned,
      isDirect: room.isDirect,
      isPinActionPending: isPinActionPending,
      isDirectActionPending: isDirectActionPending,
      isLeaveRoomPending: isLeaveRoomPending,
      child: InkWell(onTap: onTap, child: content),
    );
  }
}

class _InviteContent extends StatelessWidget {
  final RoomSummary room;
  final VoidCallback? onAcceptInvite;
  final VoidCallback? onRejectInvite;
  final bool isInviteActionPending;

  const _InviteContent({
    required this.room,
    this.onAcceptInvite,
    this.onRejectInvite,
    required this.isInviteActionPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Avatar(
          name: room.name,
          avatarUrl: room.avatarUrl,
          roomId: room.id,
          presenceState: room.presenceState,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      room.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (room.lastMessage != null)
                    _TimeText(timestamp: room.lastMessage!.timestamp),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                room.lastMessage?.content ?? 'Invited you to this room',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  FilledButton.tonal(
                    onPressed: isInviteActionPending ? null : onAcceptInvite,
                    child: const Text('Accept'),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: isInviteActionPending ? null : onRejectInvite,
                    child: const Text('Reject'),
                  ),
                  if (isInviteActionPending) ...[
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colorScheme.primary,
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class ContextMenuRegion extends StatelessWidget {
  final Widget child;
  final VoidCallback onPinToggle;
  final VoidCallback? onDirectToggle;
  final VoidCallback? onLeaveRoom;
  final bool isPinned;
  final bool isDirect;
  final bool isPinActionPending;
  final bool isDirectActionPending;
  final bool isLeaveRoomPending;

  const ContextMenuRegion({
    super.key,
    required this.child,
    required this.onPinToggle,
    this.onDirectToggle,
    this.onLeaveRoom,
    required this.isPinned,
    this.isDirect = false,
    required this.isPinActionPending,
    this.isDirectActionPending = false,
    required this.isLeaveRoomPending,
  });

  String get _pinMenuLabel {
    if (isPinActionPending) {
      return isPinned ? 'Unpinning...' : 'Pinning...';
    }

    return isPinned ? 'Unpin' : 'Pin';
  }

  String get _directMenuLabel {
    if (isDirectActionPending) {
      return isDirect ? 'Unmarking as DM...' : 'Marking as DM...';
    }

    return isDirect ? 'Unmark as DM' : 'Mark as DM';
  }

  void _showContextMenu(BuildContext context, Offset globalPosition) {
    HapticFeedback.mediumImpact();
    final colorScheme = Theme.of(context).colorScheme;

    showPopDialogMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        globalPosition.dx,
        globalPosition.dy,
      ),
      items: [
        PopupMenuItem<String>(
          value: 'pin',
          enabled: !isPinActionPending,
          child: Row(
            children: [
              Icon(
                isPinned ? Icons.push_pin : Icons.push_pin_outlined,
                size: 20,
              ),
              const SizedBox(width: 12),
              Text(_pinMenuLabel),
            ],
          ),
        ),
        if (onDirectToggle != null)
          PopupMenuItem<String>(
            value: 'direct',
            enabled: !isDirectActionPending,
            child: Row(
              children: [
                Icon(
                  isDirect
                      ? Icons.person_remove_outlined
                      : Icons.person_outline,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Text(_directMenuLabel),
              ],
            ),
          ),
        if (onLeaveRoom != null) ...[
          const PopupMenuDivider(),
          PopupMenuItem<String>(
            value: 'leave',
            enabled: !isLeaveRoomPending,
            child: Row(
              children: [
                Icon(Icons.logout, size: 20, color: colorScheme.error),
                const SizedBox(width: 12),
                Text(
                  isLeaveRoomPending ? 'Leaving room...' : 'Leave room',
                  style: TextStyle(color: colorScheme.error),
                ),
              ],
            ),
          ),
        ],
      ],
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      clipBehavior: Clip.antiAlias,
    ).then((value) {
      switch (value) {
        case 'pin':
          onPinToggle();
        case 'direct':
          onDirectToggle?.call();
        case 'leave':
          onLeaveRoom?.call();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTapDown: (details) =>
          _showContextMenu(context, details.globalPosition),
      onLongPressStart: (details) =>
          _showContextMenu(context, details.globalPosition),
      child: child,
    );
  }
}

/// Displays the room name and the content of the last message.
class _Content extends StatelessWidget {
  final RoomSummary room;

  const _Content({required this.room});

  @override
  Widget build(BuildContext context) {
    final hasUnread = room.unreadCount > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                room.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: hasUnread ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ),
            if (room.isEncrypted) ...[
              const SizedBox(width: 4),
              Icon(
                Icons.lock,
                size: 14,
                color: Theme.of(context).colorScheme.outline,
              ),
            ],
          ],
        ),
        const SizedBox(height: 2),
        _LastMessageText(message: room.lastMessage),
      ],
    );
  }
}

/// Single-line preview of the last message, prefixed with the sender's name
/// unless the message is a system event.
class _LastMessageText extends StatelessWidget {
  final RoomMessageBrief? message;

  const _LastMessageText({required this.message});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final baseStyle = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: colorScheme.onSurfaceVariant);
    final senderLabel = message?.senderLabel;

    return Text.rich(
      TextSpan(
        children: [
          if (senderLabel != null)
            TextSpan(
              text: '$senderLabel: ',
              style: TextStyle(color: colorScheme.onSurface),
            ),
          TextSpan(text: message?.content ?? ''),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: baseStyle,
    );
  }
}

class _Trailing extends StatelessWidget {
  final RoomSummary room;

  const _Trailing({required this.room});

  @override
  Widget build(BuildContext context) {
    if (room.isInvited) {
      return const SizedBox.shrink();
    }

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (room.lastMessage != null)
          _TimeText(timestamp: room.lastMessage!.timestamp),
        const SizedBox(height: 4),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (room.isPinned)
              Icon(
                Icons.push_pin,
                size: 14,
                color: Theme.of(context).colorScheme.outline,
              ),
            if (room.isPinned && room.unreadCount > 0) const SizedBox(width: 4),
            _Badge(room: room),
          ],
        ),
      ],
    );
  }
}

/// Compact, context-aware timestamp for the last message: clock time for
/// today, "Yesterday", the weekday within the past week, `M/d` within the
/// current year, and a full date beyond that.
///
/// Rebuilds when the calendar day changes so a tile left on screen across
/// midnight does not keep showing a bare clock time for yesterday's message.
class _TimeText extends StatelessWidget {
  final DateTime timestamp;

  const _TimeText({required this.timestamp});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<DateTime>(
      valueListenable: _CurrentDay.instance,
      builder: (context, today, _) => Text(
        formatRoomListTimestamp(timestamp, today),
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: Theme.of(context).colorScheme.outline),
      ),
    );
  }
}

/// Notifies listeners with the current calendar date whenever the day rolls
/// over, so date-relative labels stay accurate without per-tile timers.
class _CurrentDay extends ValueNotifier<DateTime> {
  static final instance = _CurrentDay._();

  Timer? _timer;

  _CurrentDay._() : super(_startOfDay(DateTime.now())) {
    _scheduleNextRollover();
  }

  void _scheduleNextRollover() {
    final now = DateTime.now();
    final nextMidnight = _startOfDay(now).add(const Duration(days: 1));
    _timer?.cancel();
    _timer = Timer(
      nextMidnight.difference(now) + const Duration(seconds: 1),
      () {
        value = _startOfDay(DateTime.now());
        _scheduleNextRollover();
      },
    );
  }

  static DateTime _startOfDay(DateTime time) =>
      DateTime(time.year, time.month, time.day);
}

const _weekdayNames = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

/// Formats [timestamp] relative to [today] (a date at local midnight).
String formatRoomListTimestamp(DateTime timestamp, DateTime today) {
  final local = timestamp.toLocal();
  final day = DateTime(local.year, local.month, local.day);
  final daysAgo = today.difference(day).inDays;

  if (daysAgo <= 0) {
    return '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}';
  }
  if (daysAgo == 1) return 'Yesterday';
  if (daysAgo < 7) return _weekdayNames[local.weekday - 1];
  if (local.year == today.year) return '${local.month}/${local.day}';
  return '${local.year}/${local.month}/${local.day}';
}

String _twoDigits(int value) => value.toString().padLeft(2, '0');

/// A badge widget that displays unread counts.
///
/// Shows '@' if there are unread mentions, otherwise shows the unread count.
/// If the count exceeds 99, it displays '99+'.
class _Badge extends StatelessWidget {
  final RoomSummary room;

  const _Badge({required this.room});

  @override
  Widget build(BuildContext context) {
    if (room.unreadCount == 0) {
      return const SizedBox(height: 20);
    }

    final colorScheme = Theme.of(context).colorScheme;
    final hasMentions = room.unreadMentionsCount > 0;
    final displayText = hasMentions ? '@' : _formatCount(room.unreadCount);

    return Container(
      constraints: const BoxConstraints(minWidth: 20),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: colorScheme.primary,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        displayText,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: colorScheme.onPrimary,
        ),
        textAlign: TextAlign.center,
      ),
    );
  }
}

String _formatCount(int count) {
  if (count > 99) return '99+';
  return count.toString();
}
