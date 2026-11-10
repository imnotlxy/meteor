import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/typing_users.dart';
import 'package:meteor/pages/room_list/favourite_drag_start.dart';
import 'package:meteor/services/typing_store.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/pages/room_list/room_unread_badge.dart';
import 'package:meteor/widgets/animated_ellipsis.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/mxc_image.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';

/// Shape shared by a room tile's selected background and its hover, focus
/// and splash ink.
const roomTileShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(16)),
);

/// A list tile widget that displays a summary of a Matrix room.
///
/// It shows the room avatar, name, last message, timestamp, and unread indicators.
/// Supports a context menu for pinning or lowering the room's priority,
/// filing into custom folders, marking
/// two-person rooms as direct messages, muting, marking as unread, and
/// leaving rooms.
class RoomTile extends StatelessWidget {
  final RoomSummary room;
  final RoomTileActions actions;
  final RoomTilePending pending;

  /// The row's index in the room list's [SliverReorderableList] when it is
  /// a favourite that can be dragged to another place among the favourites.
  final int? reorderIndex;

  const RoomTile({
    super.key,
    required this.room,
    required this.actions,
    this.pending = RoomTilePending.none,
    this.reorderIndex,
  });

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: room.isInvited
          ? _InviteContent(
              room: room,
              actions: actions,
              isPending: pending.invite,
            )
          : Row(
              children: [
                Avatar(
                  name: room.name,
                  avatarUrl: room.avatarUrl,
                  roomId: room.id,
                  presenceUserId: room.directUserId,
                ),
                const SizedBox(width: 12),
                Expanded(child: _Content(room: room)),
                const SizedBox(width: 8),
                _Trailing(room: room),
              ],
            ),
    );

    // Ink is painted on the nearest Material, so the tile brings its own
    // shaped one; otherwise hover and splash would ignore the rounded shape
    // and be hidden under the selected tile's background.
    final inkedContent = Material(
      type: MaterialType.transparency,
      shape: roomTileShape,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: actions.onTap,
        customBorder: roomTileShape,
        child: content,
      ),
    );

    if (room.isInvited) {
      return inkedContent;
    }

    return ContextMenuRegion(
      options: _menuOptions,
      reorderIndex: reorderIndex,
      child: inkedContent,
    );
  }

  List<RoomMenuOption> get _menuOptions {
    final onDirectToggle = room.canToggleDirect ? actions.onDirectToggle : null;
    // A room with real unread messages needs no mark to stand out.
    final onMarkUnreadToggle = room.isMarkedUnread || !room.isUnread
        ? actions.onMarkUnreadToggle
        : null;
    return [
      RoomMenuPin(
        actions.onPinToggle,
        isPinned: room.priority == RoomPriority.favourite,
        isPending: pending.priority,
      ),
      if (actions.onLowPriorityToggle case final onLowPriorityToggle?)
        RoomMenuLowPriority(
          onLowPriorityToggle,
          isLowPriority: room.priority == RoomPriority.lowPriority,
          isPending: pending.priority,
        ),
      if (actions.onEditFolders case final onEditFolders?)
        RoomMenuFolders(onEditFolders, isInFolder: room.folders.isNotEmpty),
      if (onDirectToggle != null)
        RoomMenuDirect(
          onDirectToggle,
          isDirect: room.isDirect,
          isPending: pending.direct,
        ),
      if (actions.onMuteToggle case final onMuteToggle?)
        RoomMenuMute(
          onMuteToggle,
          isMuted: room.notificationMode != RoomNotificationMode.allMessages,
          isPending: pending.mute,
        ),
      if (onMarkUnreadToggle != null)
        RoomMenuMarkUnread(
          onMarkUnreadToggle,
          isMarkedUnread: room.isMarkedUnread,
          isPending: pending.markUnread,
        ),
      if (actions.onReportRoom case final onReportRoom?)
        RoomMenuReport(onReportRoom),
      if (actions.onLeaveRoom case final onLeaveRoom?)
        RoomMenuLeave(onLeaveRoom, isPending: pending.leave),
    ];
  }
}

/// What the user can do with a room from its row in the room list. A null
/// action is not offered.
///
/// The list builds these anew for every row it builds, so a row always runs
/// what the list means now, e.g. no unread mark for the room that just
/// opened.
class RoomTileActions {
  final VoidCallback? onTap;
  final VoidCallback onPinToggle;

  /// Marks the room as low priority or ends that.
  final VoidCallback? onLowPriorityToggle;

  /// Picks the custom folders the room is in.
  final VoidCallback? onEditFolders;
  final VoidCallback? onDirectToggle;
  final VoidCallback? onMuteToggle;

  /// Toggles the manual unread mark; null e.g. for the room that is open
  /// right now.
  final VoidCallback? onMarkUnreadToggle;
  final VoidCallback? onReportRoom;
  final VoidCallback? onLeaveRoom;
  final VoidCallback? onAcceptInvite;
  final VoidCallback? onRejectInvite;
  final VoidCallback? onDeclineAndBlockInvite;

  const RoomTileActions({
    this.onTap,
    required this.onPinToggle,
    this.onLowPriorityToggle,
    this.onEditFolders,
    this.onDirectToggle,
    this.onMuteToggle,
    this.onMarkUnreadToggle,
    this.onReportRoom,
    this.onLeaveRoom,
    this.onAcceptInvite,
    this.onRejectInvite,
    this.onDeclineAndBlockInvite,
  });
}

/// Which of a room's actions are still being written, so that their entries
/// show it and cannot be chosen again meanwhile.
class RoomTilePending {
  final bool invite;
  final bool leave;

  /// Pinning or low priority, which both entries wait for as they change
  /// the same thing.
  final bool priority;
  final bool direct;
  final bool mute;
  final bool markUnread;

  static const none = RoomTilePending();

  const RoomTilePending({
    this.invite = false,
    this.leave = false,
    this.priority = false,
    this.direct = false,
    this.mute = false,
    this.markUnread = false,
  });
}

class _InviteContent extends StatelessWidget {
  final RoomSummary room;
  final RoomTileActions actions;
  final bool isPending;

  const _InviteContent({
    required this.room,
    required this.actions,
    required this.isPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Avatar(
          name: room.name,
          avatarUrl: room.avatarUrl,
          roomId: room.id,
          presenceUserId: room.directUserId,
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
                room.lastMessage?.preview.describe(l10n) ??
                    l10n.roomTileInvitedYou,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  FilledButton.tonal(
                    onPressed: isPending ? null : actions.onAcceptInvite,
                    child: Text(l10n.roomTileAcceptInvite),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: isPending ? null : actions.onRejectInvite,
                    child: Text(l10n.roomTileRejectInvite),
                  ),
                  if (actions.onDeclineAndBlockInvite
                      case final onDecline?) ...[
                    const SizedBox(width: 4),
                    IconButton(
                      onPressed: isPending ? null : onDecline,
                      tooltip: l10n.roomTileDeclineAndBlock,
                      color: colorScheme.error,
                      icon: const Icon(Icons.block),
                    ),
                  ],
                  if (isPending) ...[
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

/// An entry of a room's context menu, running [onChosen] when picked.
sealed class RoomMenuOption {
  final VoidCallback onChosen;

  const RoomMenuOption(this.onChosen);

  /// Set apart from the other entries at the end of the menu.
  bool get isDestructive => false;
}

final class RoomMenuPin extends RoomMenuOption {
  final bool isPinned;
  final bool isPending;

  const RoomMenuPin(
    super.onChosen, {
    required this.isPinned,
    required this.isPending,
  });
}

final class RoomMenuLowPriority extends RoomMenuOption {
  final bool isLowPriority;
  final bool isPending;

  const RoomMenuLowPriority(
    super.onChosen, {
    required this.isLowPriority,
    required this.isPending,
  });
}

final class RoomMenuFolders extends RoomMenuOption {
  /// Whether the room is in a custom folder already, so the menu offers to
  /// change its folders rather than to add it to one.
  final bool isInFolder;

  const RoomMenuFolders(super.onChosen, {required this.isInFolder});
}

final class RoomMenuDirect extends RoomMenuOption {
  final bool isDirect;
  final bool isPending;

  const RoomMenuDirect(
    super.onChosen, {
    required this.isDirect,
    required this.isPending,
  });
}

final class RoomMenuMute extends RoomMenuOption {
  /// Whether the room notifies less than for every message, so the menu
  /// offers to unmute it.
  final bool isMuted;
  final bool isPending;

  const RoomMenuMute(
    super.onChosen, {
    required this.isMuted,
    required this.isPending,
  });
}

final class RoomMenuMarkUnread extends RoomMenuOption {
  final bool isMarkedUnread;
  final bool isPending;

  const RoomMenuMarkUnread(
    super.onChosen, {
    required this.isMarkedUnread,
    required this.isPending,
  });
}

final class RoomMenuReport extends RoomMenuOption {
  const RoomMenuReport(super.onChosen);

  @override
  bool get isDestructive => true;
}

final class RoomMenuLeave extends RoomMenuOption {
  final bool isPending;

  const RoomMenuLeave(super.onChosen, {required this.isPending});

  @override
  bool get isDestructive => true;
}

/// Opens a room's context menu of [options] on a secondary click or long
/// press of [child].
class ContextMenuRegion extends StatelessWidget {
  final Widget child;
  final List<RoomMenuOption> options;

  /// Set for a favourite that can be dragged, see [RoomTile.reorderIndex]. A
  /// long press then lifts the row, and the menu opens once it is released
  /// in place.
  final int? reorderIndex;

  const ContextMenuRegion({
    super.key,
    required this.child,
    required this.options,
    this.reorderIndex,
  });

  PopDialogMenuItem<RoomMenuOption> _menuItem(
    RoomMenuOption option,
    AppLocalizations l10n,
  ) {
    final (icon, label, isPending) = switch (option) {
      RoomMenuPin(:final isPinned, :final isPending) => (
        isPinned ? Icons.push_pin : Icons.push_pin_outlined,
        switch ((isPending, isPinned)) {
          (true, true) => l10n.roomTileUnpinning,
          (true, false) => l10n.roomTilePinning,
          (false, true) => l10n.roomTileUnpin,
          (false, false) => l10n.roomTilePin,
        },
        isPending,
      ),
      RoomMenuLowPriority(:final isLowPriority, :final isPending) => (
        isLowPriority ? Icons.arrow_upward : Icons.arrow_downward,
        switch ((isPending, isLowPriority)) {
          (true, true) => l10n.roomTileRemovingLowPriority,
          (true, false) => l10n.roomTileMarkingLowPriority,
          (false, true) => l10n.roomTileRemoveLowPriority,
          (false, false) => l10n.roomTileMarkLowPriority,
        },
        isPending,
      ),
      RoomMenuFolders(:final isInFolder) => (
        Icons.drive_file_move_outline,
        isInFolder ? l10n.roomTileChangeFolders : l10n.roomTileAddToFolder,
        false,
      ),
      RoomMenuDirect(:final isDirect, :final isPending) => (
        isDirect ? Icons.person_remove_outlined : Icons.person_outline,
        switch ((isPending, isDirect)) {
          (true, true) => l10n.roomTileUnmarkingDirect,
          (true, false) => l10n.roomTileMarkingDirect,
          (false, true) => l10n.roomTileUnmarkDirect,
          (false, false) => l10n.roomTileMarkDirect,
        },
        isPending,
      ),
      RoomMenuMute(:final isMuted, :final isPending) => (
        isMuted
            ? Icons.notifications_active_outlined
            : Icons.notifications_off_outlined,
        isMuted ? l10n.roomTileUnmute : l10n.roomTileMute,
        isPending,
      ),
      RoomMenuMarkUnread(:final isMarkedUnread, :final isPending) => (
        isMarkedUnread
            ? Icons.mark_chat_read_outlined
            : Icons.mark_chat_unread_outlined,
        isMarkedUnread
            ? l10n.roomTileRemoveUnreadMark
            : l10n.roomTileMarkUnread,
        isPending,
      ),
      RoomMenuReport() => (Icons.flag_outlined, l10n.roomReport, false),
      RoomMenuLeave(:final isPending) => (
        Icons.logout,
        isPending ? l10n.roomTileLeavingRoom : l10n.roomTileLeaveRoom,
        isPending,
      ),
    };
    return PopDialogMenuItem<RoomMenuOption>(
      value: option,
      enabled: !isPending,
      icon: icon,
      label: label,
      destructive: option.isDestructive,
    );
  }

  /// [withHaptics] is off when lifting the row already gave the feedback.
  void _showContextMenu(
    BuildContext context,
    Offset globalPosition, {
    bool withHaptics = true,
  }) {
    if (withHaptics) {
      HapticFeedback.mediumImpact();
    }
    final l10n = context.l10n;

    showPopDialogMenu<RoomMenuOption>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        globalPosition.dx,
        globalPosition.dy,
      ),
      items: [
        for (final option in options)
          if (!option.isDestructive) _menuItem(option, l10n),
        if (options.any((option) => option.isDestructive))
          const PopupMenuDivider(),
        for (final option in options)
          if (option.isDestructive) _menuItem(option, l10n),
      ],
    ).then((option) => option?.onChosen());
  }

  @override
  Widget build(BuildContext context) {
    final reorderIndex = this.reorderIndex;
    if (reorderIndex == null) {
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapDown: (details) =>
            _showContextMenu(context, details.globalPosition),
        onLongPressStart: (details) =>
            _showContextMenu(context, details.globalPosition),
        child: child,
      );
    }
    return Semantics(
      onLongPress: () => _showContextMenuAtCenter(context),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapDown: (details) =>
            _showContextMenu(context, details.globalPosition),
        child: FavouriteDragStart(
          index: reorderIndex,
          onHeldInPlace: (position) =>
              _showContextMenu(context, position, withHaptics: false),
          child: child,
        ),
      ),
    );
  }

  void _showContextMenuAtCenter(BuildContext context) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      return;
    }
    _showContextMenu(context, box.localToGlobal(box.size.center(Offset.zero)));
  }
}

/// Displays the room name and the content of the last message.
class _Content extends StatelessWidget {
  final RoomSummary room;

  const _Content({required this.room});

  @override
  Widget build(BuildContext context) {
    final hasUnread = room.unreadCount > 0 || room.isMarkedUnread;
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
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ],
          ],
        ),
        const SizedBox(height: 2),
        if (room.successor != null)
          const _ReplacedText()
        else
          ValueListenableBuilder(
            valueListenable: TypingStore.instance.watch(room.id),
            builder: (context, typingUsers, preview) => typingUsers.isEmpty
                ? preview!
                : _TypingText(users: typingUsers, isDirect: room.isDirect),
            child: switch (room.draftPreview) {
              final draft? => _DraftText(draft: draft),
              null => _LastMessageText(
                roomId: room.id,
                message: room.lastMessage,
                senderLabel: room.lastMessageSenderLabel(context.l10n),
              ),
            },
          ),
      ],
    );
  }
}

/// Who is typing, in place of the preview until they stop.
class _TypingText extends StatelessWidget {
  final List<TypingUser> users;

  /// A direct chat names nobody when only the other person types.
  final bool isDirect;

  const _TypingText({required this.users, required this.isDirect});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final names = [for (final user in users) user.displayName];
    final style = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: Theme.of(context).colorScheme.primary);
    return LayoutBuilder(
      builder: (context, constraints) {
        final text = switch (names) {
          [_] when isDirect => l10n.roomTileTypingDirect,
          [final name] => l10n.roomTileTypingOne(name),
          [final first, final second]
              when _fits(
                context,
                l10n.roomTileTypingTwo(first, second),
                style,
                constraints.maxWidth,
              ) =>
            l10n.roomTileTypingTwo(first, second),
          _ => l10n.roomTileTypingMany(names.length),
        };
        return Row(
          children: [
            Flexible(
              child: Text.rich(
                withEmojiFont(TextSpan(text: text), AppFonts.of(context).emoji),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
            AnimatedEllipsis(style: style),
          ],
        );
      },
    );
  }

  /// Two names cut short would run into the animated dots, so a pair that
  /// doesn't fit together with the dots is counted instead. Measured with
  /// the same emoji font as drawn, since emoji widths differ between fonts.
  static bool _fits(
    BuildContext context,
    String text,
    TextStyle? style,
    double maxWidth,
  ) {
    final painter = TextPainter(
      text: TextSpan(
        style: DefaultTextStyle.of(context).style.merge(style),
        children: [
          withEmojiFont(TextSpan(text: text), AppFonts.of(context).emoji),
          const TextSpan(text: '...'),
        ],
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout(maxWidth: maxWidth);
    final fits = !painter.didExceedMaxLines;
    painter.dispose();
    return fits;
  }
}

/// Marks a room that was upgraded while the user has not joined the room
/// that replaced it; once they have, the old room leaves the list.
class _ReplacedText extends StatelessWidget {
  const _ReplacedText();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: colorScheme.onSurfaceVariant);
    return Row(
      children: [
        Icon(Icons.move_up, size: 16, color: colorScheme.onSurfaceVariant),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            context.l10n.roomTileReplaced,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
        ),
      ],
    );
  }
}

/// Unsent text of the room's composer, which replaces the last message
/// preview like in most chat apps.
class _DraftText extends StatelessWidget {
  final String draft;

  const _DraftText({required this.draft});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Text.rich(
      withEmojiFont(
        TextSpan(
          children: [
            TextSpan(
              text: context.l10n.roomTileDraftPrefix,
              style: TextStyle(color: colorScheme.primary),
            ),
            TextSpan(text: draft),
          ],
        ),
        AppFonts.of(context).emoji,
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.bodyMedium
          ?.copyWith(color: colorScheme.onSurfaceVariant),
    );
  }
}

/// Single-line preview of the last message, prefixed with [senderLabel]. Like Telegram, media shows a small
/// thumbnail followed by only its caption, and custom emoticons are drawn
/// inline.
class _LastMessageText extends StatelessWidget {
  final String roomId;
  final RoomMessageBrief? message;

  final String? senderLabel;

  const _LastMessageText({
    required this.roomId,
    required this.message,
    required this.senderLabel,
  });

  @override
  Widget build(BuildContext context) {
    final thumbnail = message?.preview.thumbnail;
    if (thumbnail == null) {
      return _LastMessageLine(
        roomId: roomId,
        message: message,
        senderLabel: senderLabel,
      );
    }
    return MessageImageFailureBuilder(
      roomId: roomId,
      imageSource: thumbnail.source,
      builder: (context, hasFailed) => _LastMessageLine(
        roomId: roomId,
        message: message,
        senderLabel: senderLabel,
        thumbnailHasFailed: hasFailed,
      ),
    );
  }
}

class _LastMessageLine extends StatelessWidget {
  /// Fits within the 20 px line of `bodyMedium`, so a thumbnail never makes the
  /// tile taller than a text-only one.
  static const double _thumbnailExtent = 20;
  static const double _emoticonExtent = 18;

  final String roomId;
  final RoomMessageBrief? message;
  final String? senderLabel;

  /// A broken thumbnail no longer shows the kind of media, so the preview
  /// names it in text as if there were no thumbnail.
  final bool thumbnailHasFailed;

  const _LastMessageLine({
    required this.roomId,
    required this.message,
    required this.senderLabel,
    this.thumbnailHasFailed = false,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final baseStyle = Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: colorScheme.onSurfaceVariant);
    final l10n = context.l10n;
    final preview = message?.shownPreview;
    final emoteSender = preview != null && preview.isEmote
        ? message?.senderName
        : null;
    if (preview != null && preview.type == MessagePreviewType.reaction) {
      return _ReactionLine(
        preview: preview,
        senderLabel: senderLabel,
        emoticonExtent: _emoticonExtent,
        style: baseStyle,
      );
    }
    final prefix = emoteSender == null ? senderLabel : null;
    final thumbnail = preview?.thumbnail;
    final showsThumbnailOnly = thumbnail != null && !thumbnailHasFailed;
    final text = showsThumbnailOnly
        ? preview?.captionBesideThumbnail ?? ''
        : preview?.describe(l10n) ?? '';
    final textNamesMedia =
        !showsThumbnailOnly &&
        (preview?.type == MessagePreviewType.sticker ||
            preview?.captionBesideThumbnail == null);

    final previewSpan = TextSpan(
      children: [
        if (prefix case final sender?)
          TextSpan(
            text: l10n.roomTileSenderPrefix(sender),
            style: TextStyle(color: colorScheme.onSurface),
          ),
        if (emoteSender != null)
          TextSpan(text: l10n.messageEmote(emoteSender, '')),
        if (thumbnail != null)
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(
              padding: const EdgeInsetsDirectional.only(end: 4),
              child: Semantics(
                label: textNamesMedia ? null : preview?.mediaLabel(l10n),
                excludeSemantics: true,
                child: _PreviewThumbnail(
                  roomId: roomId,
                  thumbnail: thumbnail,
                  extent: _thumbnailExtent,
                  isSticker: preview?.type == MessagePreviewType.sticker,
                ),
              ),
            ),
          ),
        if (preview != null && preview.spans.isNotEmpty)
          for (final span in preview.spans)
            switch (span.emoticonUrl) {
              final url? => WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: MxcImage(
                  url: url,
                  height: _emoticonExtent,
                  original: true,
                  semanticLabel: span.text,
                ),
              ),
              null => TextSpan(text: span.text),
            }
        else
          TextSpan(text: text),
      ],
    );

    return Text.rich(
      withEmojiFont(previewSpan, AppFonts.of(context).emoji),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: baseStyle,
    );
  }
}

/// Someone's reaction to a message of the user, as one sentence that names
/// who reacted itself instead of taking the "Name: " prefix. A custom image
/// is drawn where the sentence has the reaction.
class _ReactionLine extends StatelessWidget {
  /// Stands for the reaction in the localized sentence until the image takes
  /// its place; U+FFFC is the character text uses for an embedded object.
  static const String _imagePlaceholder = '\uFFFC';

  final MessagePreview preview;
  final String? senderLabel;
  final double emoticonExtent;
  final TextStyle? style;

  const _ReactionLine({
    required this.preview,
    required this.senderLabel,
    required this.emoticonExtent,
    required this.style,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final label = preview.reactionLabel(l10n);
    final imageUrl = preview.reactionImageUrl;
    final sentence = preview.describeReaction(
      l10n,
      reaction: imageUrl == null ? label : _imagePlaceholder,
      sender: senderLabel,
    );
    final imageAt = imageUrl == null ? -1 : sentence.indexOf(_imagePlaceholder);
    final span = imageUrl == null || imageAt < 0
        ? TextSpan(text: sentence)
        : TextSpan(
            children: [
              TextSpan(text: sentence.substring(0, imageAt)),
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: MxcImage(
                  url: imageUrl,
                  height: emoticonExtent,
                  original: true,
                  semanticLabel: label,
                  fallback: Text(label, style: style, maxLines: 1),
                ),
              ),
              TextSpan(
                text: sentence.substring(imageAt + _imagePlaceholder.length),
              ),
            ],
          );
    return Text.rich(
      withEmojiFont(span, AppFonts.of(context).emoji),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }
}

/// The picture of an image, video or sticker preview. Spoilers stay blurred,
/// and failed downloads fall back to the image's placeholder silently.
class _PreviewThumbnail extends StatelessWidget {
  static const double _spoilerBlurSigma = 3;

  final String roomId;
  final PreviewThumbnail thumbnail;
  final double extent;
  final bool isSticker;

  const _PreviewThumbnail({
    required this.roomId,
    required this.thumbnail,
    required this.extent,
    required this.isSticker,
  });

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(4);
    final image = MessageImagePreview(
      roomId: roomId,
      imageSource: thumbnail.source,
      imageThumbnailSource: thumbnail.thumbnailSource,
      blurhash: thumbnail.blurhash,
      width: extent,
      height: extent,
      borderRadius: thumbnail.isSpoiler ? BorderRadius.zero : borderRadius,
      fit: isSticker ? BoxFit.contain : BoxFit.cover,
      isSticker: isSticker,
    );
    if (!thumbnail.isSpoiler) {
      return image;
    }
    return ClipRRect(
      borderRadius: borderRadius,
      child: ImageFiltered(
        imageFilter: ImageFilter.blur(
          sigmaX: _spoilerBlurSigma,
          sigmaY: _spoilerBlurSigma,
        ),
        child: image,
      ),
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

    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final (IconData, String)? modeMarker = switch (room.notificationMode) {
      RoomNotificationMode.allMessages => null,
      RoomNotificationMode.mentionsOnly => (
        Icons.notifications_paused_outlined,
        l10n.roomTileMentionsOnly,
      ),
      RoomNotificationMode.mute => (
        Icons.notifications_off_outlined,
        l10n.roomTileMuted,
      ),
    };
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
                color: colorScheme.onSurfaceVariant,
              ),
            if (room.isPinned && modeMarker != null) const SizedBox(width: 4),
            if (modeMarker case (final icon, final label))
              Icon(
                icon,
                size: 14,
                color: colorScheme.onSurfaceVariant,
                semanticLabel: label,
              ),
            if ((room.isPinned || modeMarker != null) &&
                RoomUnreadBadge.isShownFor(room))
              const SizedBox(width: 4),
            SizedBox(
              height: 20,
              child: Center(child: RoomUnreadBadge(room: room)),
            ),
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
        formatRoomListTimestamp(timestamp, today, context.l10n),
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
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

/// Formats [timestamp] relative to [today] (a date at local midnight).
String formatRoomListTimestamp(
  DateTime timestamp,
  DateTime today,
  AppLocalizations l10n,
) {
  final local = timestamp.toLocal();
  final day = DateTime(local.year, local.month, local.day);
  final daysAgo = today.difference(day).inDays;
  final locale = l10n.localeName;

  if (daysAgo <= 0) return DateFormat.Hm(locale).format(local);
  if (daysAgo == 1) return l10n.yesterday;
  if (daysAgo < 7) return DateFormat.E(locale).format(local);
  if (local.year == today.year) return DateFormat.Md(locale).format(local);
  return DateFormat.yMd(locale).format(local);
}
