part of 'chat_room_page.dart';

class _ChatHeader extends StatelessWidget {
  final String roomName;
  final double chatFontScale;
  final VoidCallback? onBack;
  final VoidCallback onSearch;
  final VoidCallback onOpenRoomDetails;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeader({
    required this.roomName,
    required this.chatFontScale,
    required this.onSearch,
    required this.onOpenRoomDetails,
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
                onOpenRoomDetails: onOpenRoomDetails,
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
    return InkWell(
      onTap: onOpenRoomDetails,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text(
            roomName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _scaledChatTextStyleOrNull(
              Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
              chatFontScale,
            ),
          ),
        ),
      ),
    );
  }
}

class _ChatHeaderMenu extends StatelessWidget {
  final double chatFontScale;
  final VoidCallback onOpenRoomDetails;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeaderMenu({
    required this.chatFontScale,
    required this.onOpenRoomDetails,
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
      case _ChatRoomAction.leaveRoom:
        onLeaveRoom?.call();
    }
  }

  List<PopupMenuEntry<_ChatRoomAction>> _buildMenuItems(BuildContext context) {
    return [
      _buildMenuItem(
        context: context,
        value: _ChatRoomAction.roomDetails,
        icon: Icons.info_outline,
        label: 'Room details',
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

enum _ChatRoomAction { roomDetails, leaveRoom }
