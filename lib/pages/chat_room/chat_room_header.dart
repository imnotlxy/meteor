part of 'chat_room_page.dart';

class _ChatHeader extends StatelessWidget {
  final String roomName;
  final double chatFontScale;
  final VoidCallback? onBack;
  final VoidCallback onSearch;
  final VoidCallback onInviteUsers;
  final VoidCallback onViewMembers;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeader({
    required this.roomName,
    required this.chatFontScale,
    required this.onSearch,
    required this.onInviteUsers,
    required this.onViewMembers,
    this.onBack,
    this.onLeaveRoom,
    required this.isLeaveRoomPending,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Material(
      color: colorScheme.surface,
      surfaceTintColor: Colors.transparent,
      child: SafeArea(
        bottom: false,
        child: Container(
          height: kToolbarHeight,
          padding: const EdgeInsetsDirectional.only(end: 4),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: colorScheme.outlineVariant.withValues(alpha: 0.35),
              ),
            ),
          ),
          child: Row(
            children: [
              _buildBackButton(),
              Expanded(child: _buildRoomTitle(context)),
              IconButton(
                icon: const Icon(Icons.search),
                tooltip: 'Search messages',
                onPressed: onSearch,
              ),
              _ChatHeaderMenu(
                chatFontScale: chatFontScale,
                onInviteUsers: onInviteUsers,
                onViewMembers: onViewMembers,
                onLeaveRoom: onLeaveRoom,
                isLeaveRoomPending: isLeaveRoomPending,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBackButton() {
    final onBack = this.onBack;
    if (onBack == null) {
      return const SizedBox(width: 12);
    }

    return IconButton(icon: const Icon(Icons.arrow_back), onPressed: onBack);
  }

  Widget _buildRoomTitle(BuildContext context) {
    return Text(
      roomName,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: _scaledChatTextStyleOrNull(
        Theme.of(
          context,
        ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
        chatFontScale,
      ),
    );
  }
}

class _ChatHeaderMenu extends StatelessWidget {
  final double chatFontScale;
  final VoidCallback onInviteUsers;
  final VoidCallback onViewMembers;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeaderMenu({
    required this.chatFontScale,
    required this.onInviteUsers,
    required this.onViewMembers,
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
      case _ChatRoomAction.viewMembers:
        onViewMembers();
      case _ChatRoomAction.inviteUsers:
        onInviteUsers();
      case _ChatRoomAction.leaveRoom:
        onLeaveRoom?.call();
    }
  }

  List<PopupMenuEntry<_ChatRoomAction>> _buildMenuItems(BuildContext context) {
    return [
      _buildMenuItem(
        context: context,
        value: _ChatRoomAction.viewMembers,
        icon: Icons.group_outlined,
        label: 'Members',
      ),
      _buildMenuItem(
        context: context,
        value: _ChatRoomAction.inviteUsers,
        icon: Icons.person_add_alt_1_outlined,
        label: 'Invite users',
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
          isLeaveRoomPending ? 'Leaving room...' : 'Leave room',
          style: _scaledChatTextStyle(
            TextStyle(color: colorScheme.error),
            chatFontScale,
          ),
        ),
      ),
    );
  }
}

enum _ChatRoomAction { viewMembers, inviteUsers, leaveRoom }
