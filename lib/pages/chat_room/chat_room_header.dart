import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/pages/call/call_button.dart';
import 'package:meteor/pages/chat_room/chat_text_style.dart';
import 'package:meteor/widgets/menu_icon_button.dart';
import 'package:meteor/widgets/transfers_button.dart';
import 'package:meteor/widgets/user_presence.dart';
import 'package:meteor/services/account_scope.dart';

/// Header of a room's main timeline: the room's name, presence or member
/// count, and the room's actions.
class ChatHeader extends StatelessWidget {
  final String roomId;
  final String roomName;
  final String? directUserId;

  /// Shown under the name of a room that is not a direct chat.
  final int? joinedMembersCount;
  final double chatFontScale;
  final VoidCallback? onBack;
  final VoidCallback onSearch;
  final VoidCallback onOpenRoomDetails;

  /// Opens the profile of the other member of a direct chat; null in any
  /// other room.
  final VoidCallback? onOpenDirectUserProfile;
  final VoidCallback onOpenThreads;
  final VoidCallback onOpenChatBackground;

  /// Null while the homeserver is not known to find events by date.
  final VoidCallback? onJumpToDate;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const ChatHeader({
    super.key,
    required this.roomId,
    required this.roomName,
    this.directUserId,
    this.joinedMembersCount,
    required this.chatFontScale,
    required this.onSearch,
    required this.onOpenRoomDetails,
    this.onOpenDirectUserProfile,
    required this.onOpenThreads,
    required this.onOpenChatBackground,
    this.onJumpToDate,
    this.onBack,
    this.onLeaveRoom,
    required this.isLeaveRoomPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Material(
      color: colorScheme.surface,
      child: SafeArea(
        bottom: false,
        child: Container(
          height: kToolbarHeight,
          padding: const EdgeInsetsDirectional.only(end: 4),
          child: Row(
            children: [
              _buildBackButton(context),
              Expanded(child: _buildRoomTitle(context)),
              CallButton(roomId: roomId),
              IconButton(
                icon: const Icon(Icons.search),
                tooltip: context.l10n.messageSearchTitle,
                onPressed: onSearch,
              ),
              // The room list shows it beside a two-pane chat.
              if (onBack != null) const TransfersButton(),
              _ChatHeaderMenu(
                onOpenRoomDetails: onOpenRoomDetails,
                onOpenDirectUserProfile: onOpenDirectUserProfile,
                onOpenThreads: onOpenThreads,
                onOpenChatBackground: onOpenChatBackground,
                onJumpToDate: onJumpToDate,
                onLeaveRoom: onLeaveRoom,
                isLeaveRoomPending: isLeaveRoomPending,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBackButton(BuildContext context) {
    final onBack = this.onBack;
    if (onBack == null) {
      return const SizedBox(width: 12);
    }

    return IconButton(
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      icon: const Icon(Icons.arrow_back),
      onPressed: onBack,
    );
  }

  Widget _buildRoomTitle(BuildContext context) {
    final directUserId = this.directUserId;
    final joinedMembersCount = this.joinedMembersCount;
    final title = Text(
      roomName,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: scaledChatTextStyleOrNull(
        Theme.of(context).textTheme.titleMedium
            ?.copyWith(fontWeight: FontWeight.w600),
        chatFontScale,
      ),
    );

    return InkWell(
      onTap: onOpenRoomDetails,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              title,
              if (directUserId != null)
                _ChatHeaderPresence(userId: directUserId)
              else if (joinedMembersCount != null && joinedMembersCount > 0)
                Text(
                  context.l10n.chatHeaderMemberCount(joinedMembersCount),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The direct chat partner's presence under the room name; collapses to
/// nothing when presence is unknown, e.g. on servers that disable it.
class _ChatHeaderPresence extends StatefulWidget {
  final String userId;

  const _ChatHeaderPresence({required this.userId});

  @override
  State<_ChatHeaderPresence> createState() => _ChatHeaderPresenceState();
}

class _ChatHeaderPresenceState extends State<_ChatHeaderPresence>
    with AccountScoped {
  @override
  void initState() {
    super.initState();
    unawaited(account.presence.refresh(widget.userId));
  }

  @override
  void didUpdateWidget(covariant _ChatHeaderPresence oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.userId != widget.userId) {
      unawaited(account.presence.refresh(widget.userId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;

    return UserPresenceBuilder(
      userId: widget.userId,
      builder: (context, presence) {
        if (!presence.isKnown) {
          return const SizedBox.shrink();
        }
        return Row(
          children: [
            if (PresenceDot.isShownFor(presence.state)) ...[
              PresenceDot(state: presence.state, size: 8),
              const SizedBox(width: 6),
            ],
            Expanded(
              child: PresenceStatusText(
                presence: presence,
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _ChatHeaderMenu extends StatelessWidget {
  final VoidCallback onOpenRoomDetails;
  final VoidCallback? onOpenDirectUserProfile;
  final VoidCallback onOpenThreads;
  final VoidCallback onOpenChatBackground;
  final VoidCallback? onJumpToDate;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeaderMenu({
    required this.onOpenRoomDetails,
    required this.onOpenDirectUserProfile,
    required this.onOpenThreads,
    required this.onOpenChatBackground,
    required this.onJumpToDate,
    required this.onLeaveRoom,
    required this.isLeaveRoomPending,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final onLeaveRoom = this.onLeaveRoom;

    return MenuIconButton(
      menuChildren: [
        if (onOpenDirectUserProfile case final onOpenDirectUserProfile?)
          _buildMenuItem(
            icon: Icons.person_outline,
            label: l10n.chatHeaderViewProfile,
            onPressed: onOpenDirectUserProfile,
          ),
        _buildMenuItem(
          icon: Icons.info_outline,
          label: l10n.chatHeaderRoomDetails,
          onPressed: onOpenRoomDetails,
        ),
        _buildMenuItem(
          icon: Icons.forum_outlined,
          label: l10n.threadListTitle,
          onPressed: onOpenThreads,
        ),
        if (onJumpToDate case final onJumpToDate?)
          _buildMenuItem(
            icon: Icons.event_outlined,
            label: l10n.chatRoomJumpToDate,
            onPressed: onJumpToDate,
          ),
        _buildMenuItem(
          icon: Icons.wallpaper_outlined,
          label: l10n.chatBackgroundTitle,
          onPressed: onOpenChatBackground,
        ),
        if (onLeaveRoom != null) ...[
          const Divider(),
          _buildMenuItem(
            icon: Icons.logout,
            label: isLeaveRoomPending
                ? l10n.chatHeaderLeavingRoom
                : l10n.chatHeaderLeaveRoom,
            onPressed: isLeaveRoomPending ? null : onLeaveRoom,
            style: destructiveMenuItemStyle(Theme.of(context).colorScheme),
          ),
        ],
      ],
    );
  }

  Widget _buildMenuItem({
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
    ButtonStyle? style,
  }) {
    return MenuItemButton(
      leadingIcon: Icon(icon),
      style: style,
      onPressed: onPressed,
      child: Text(label),
    );
  }
}

/// Header of a thread view: names the thread's room under the title.
class ThreadHeader extends StatelessWidget {
  final String roomName;
  final double chatFontScale;
  final VoidCallback? onBack;
  final IconData backIcon;

  const ThreadHeader({
    super.key,
    required this.roomName,
    required this.chatFontScale,
    required this.onBack,
    required this.backIcon,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final onBack = this.onBack;

    return Material(
      color: theme.colorScheme.surface,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: kToolbarHeight,
          child: Row(
            children: [
              if (onBack == null)
                const SizedBox(width: 16)
              else
                IconButton(
                  icon: Icon(backIcon),
                  tooltip: context.l10n.chatHeaderCloseThread,
                  onPressed: onBack,
                ),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.l10n.chatHeaderThreadTitle,
                      style: scaledChatTextStyleOrNull(
                        theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                        chatFontScale,
                      ),
                    ),
                    Text(
                      roomName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: scaledChatTextStyleOrNull(
                        theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                        chatFontScale,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
            ],
          ),
        ),
      ),
    );
  }
}
