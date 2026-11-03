part of 'chat_room_page.dart';

class _ChatHeader extends StatelessWidget {
  final String roomName;
  final String? directUserId;

  /// Shown under the name of a room that is not a direct chat.
  final int? joinedMembersCount;
  final double chatFontScale;
  final VoidCallback? onBack;
  final VoidCallback onSearch;
  final VoidCallback onOpenRoomDetails;
  final VoidCallback onOpenThreads;

  /// Null while the homeserver is not known to find events by date.
  final VoidCallback? onJumpToDate;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeader({
    super.key,
    required this.roomName,
    this.directUserId,
    this.joinedMembersCount,
    required this.chatFontScale,
    required this.onSearch,
    required this.onOpenRoomDetails,
    required this.onOpenThreads,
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
              IconButton(
                icon: const Icon(Icons.search),
                tooltip: context.l10n.messageSearchTitle,
                onPressed: onSearch,
              ),
              // The room list shows it beside a two-pane chat.
              if (onBack != null) const TransfersButton(),
              _ChatHeaderMenu(
                chatFontScale: chatFontScale,
                onOpenRoomDetails: onOpenRoomDetails,
                onOpenThreads: onOpenThreads,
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
      style: _scaledChatTextStyleOrNull(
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

class _ChatHeaderPresenceState extends State<_ChatHeaderPresence> {
  @override
  void initState() {
    super.initState();
    unawaited(PresenceStore.instance.refresh(widget.userId));
  }

  @override
  void didUpdateWidget(covariant _ChatHeaderPresence oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.userId != widget.userId) {
      unawaited(PresenceStore.instance.refresh(widget.userId));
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
  final double chatFontScale;
  final VoidCallback onOpenRoomDetails;
  final VoidCallback onOpenThreads;
  final VoidCallback? onJumpToDate;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeaderMenu({
    required this.chatFontScale,
    required this.onOpenRoomDetails,
    required this.onOpenThreads,
    required this.onJumpToDate,
    required this.onLeaveRoom,
    required this.isLeaveRoomPending,
  });

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<_ChatRoomAction>(
      icon: const Icon(Icons.more_vert),
      onSelected: _handleActionSelected,
      itemBuilder: _buildMenuItems,
    );
  }

  void _handleActionSelected(_ChatRoomAction action) {
    switch (action) {
      case _ChatRoomAction.roomDetails:
        onOpenRoomDetails();
      case _ChatRoomAction.threads:
        onOpenThreads();
      case _ChatRoomAction.jumpToDate:
        onJumpToDate?.call();
      case _ChatRoomAction.leaveRoom:
        onLeaveRoom?.call();
    }
  }

  List<PopupMenuEntry<_ChatRoomAction>> _buildMenuItems(BuildContext context) {
    final l10n = context.l10n;
    return [
      _buildMenuItem(
        context: context,
        value: _ChatRoomAction.roomDetails,
        icon: Icons.info_outline,
        label: l10n.chatHeaderRoomDetails,
      ),
      _buildMenuItem(
        context: context,
        value: _ChatRoomAction.threads,
        icon: Icons.forum_outlined,
        label: l10n.threadListTitle,
      ),
      if (onJumpToDate != null)
        _buildMenuItem(
          context: context,
          value: _ChatRoomAction.jumpToDate,
          icon: Icons.event_outlined,
          label: l10n.chatRoomJumpToDate,
        ),
      if (onLeaveRoom != null) ...[
        const PopupMenuDivider(),
        _buildLeaveRoomMenuItem(context),
      ],
    ];
  }

  PopupMenuItem<_ChatRoomAction> _buildMenuItem({
    required BuildContext context,
    required _ChatRoomAction value,
    required IconData icon,
    required String label,
  }) {
    return PopupMenuItem(
      value: value,
      child: ListTile(
        leading: Icon(icon),
        title: Text(
          label,
          style: _scaledChatTextStyleOrNull(
            Theme.of(context).textTheme.bodyLarge,
            chatFontScale,
          ),
        ),
      ),
    );
  }

  PopupMenuItem<_ChatRoomAction> _buildLeaveRoomMenuItem(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return PopupMenuItem(
      value: _ChatRoomAction.leaveRoom,
      enabled: !isLeaveRoomPending,
      child: ListTile(
        leading: Icon(Icons.logout, color: colorScheme.error),
        title: Text(
          isLeaveRoomPending
              ? context.l10n.chatHeaderLeavingRoom
              : context.l10n.chatHeaderLeaveRoom,
          style: _scaledChatTextStyle(
            TextStyle(color: colorScheme.error),
            chatFontScale,
          ),
        ),
      ),
    );
  }
}

enum _ChatRoomAction { roomDetails, threads, jumpToDate, leaveRoom }

/// Header of a thread view: names the thread's room under the title.
class _ThreadHeader extends StatelessWidget {
  final String roomName;
  final double chatFontScale;
  final VoidCallback? onBack;
  final IconData backIcon;

  const _ThreadHeader({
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
                      style: _scaledChatTextStyleOrNull(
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
                      style: _scaledChatTextStyleOrNull(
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
