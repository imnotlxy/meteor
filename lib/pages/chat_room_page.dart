import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:meteor/constants/layout.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/pages/invite_users_page.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:meteor/widgets/avatar.dart';

/// A pure chat content widget that displays messages and a compose bar.
///
/// This widget can be embedded in a two-pane layout or presented as a standalone
/// route on narrow screens. When used as a standalone route, the parent can
/// provide [onBack] and [onEnterTwoPane] callbacks to coordinate responsive
/// navigation.
class ChatRoomPage extends StatefulWidget {
  final String roomId;
  final String roomName;
  final VoidCallback? onBack;
  final VoidCallback? onEnterTwoPane;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const ChatRoomPage({
    super.key,
    required this.roomId,
    required this.roomName,
    this.onBack,
    this.onEnterTwoPane,
    this.onLeaveRoom,
    this.isLeaveRoomPending = false,
  });

  @override
  State<ChatRoomPage> createState() => _ChatRoomPageState();
}

class _ChatRoomPageState extends State<ChatRoomPage> {
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  static const int _previousMessagesPageSize = 30;
  static const int _viewportFillPreviousMessagesPageLimit = 4;
  static const double _loadPreviousMessagesScrollThreshold = 240;

  late final FocusNode _inputFocusNode;
  late final StreamSubscription _messagesSubscription;
  late final StreamSubscription _loadPreviousMessagesSubscription;
  List<ChatMessage> _messages = [];
  List<String> _typingUsers = [];
  String? _lastReadReceiptMessageId;
  bool _canSend = false;
  bool _hasHandledTwoPaneTransition = false;
  bool _isLoading = true;
  bool _isLoadingPreviousMessages = false;
  bool _hasMorePreviousMessages = true;
  int _viewportFillPreviousMessagesPageCount = 0;

  @override
  void initState() {
    super.initState();
    _textController.addListener(_onTextChanged);
    _scrollController.addListener(_onScroll);
    _inputFocusNode = FocusNode(onKeyEvent: _handleKeyEvent);
    _messagesSubscription = ChatMessagesResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || response.roomId != widget.roomId) {
        return;
      }

      final shouldJumpToBottom = _isLoading || _isNearBottom;
      final messages = response.toUiModels();
      setState(() {
        _messages = messages;
        _typingUsers = response.typingUsers;
        _isLoading = false;
      });
      _markLatestVisibleMessageAsRead(messages);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        if (shouldJumpToBottom) {
          _jumpToBottom();
        }
        _loadPreviousMessagesIfViewportUnderfilled();
      });
    });
    _loadPreviousMessagesSubscription = LoadPreviousMessagesResponse
        .rustSignalStream
        .listen((signalPack) {
          final response = signalPack.message;
          if (!mounted || response.roomId != widget.roomId) {
            return;
          }

          setState(() {
            _isLoadingPreviousMessages = false;
            if (response.success && response.reachedStart) {
              _hasMorePreviousMessages = false;
            }
          });
          if (response.success) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) {
                _loadPreviousMessagesIfViewportUnderfilled();
              }
            });
          }

          if (!response.success) {
            final error = response.error ?? 'Failed to load previous messages';
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(error)));
          }
        });
    RequestChatMessages(roomId: widget.roomId).sendSignalToRust();
  }

  @override
  void dispose() {
    _messagesSubscription.cancel();
    _loadPreviousMessagesSubscription.cancel();
    _textController.dispose();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _inputFocusNode.dispose();
    super.dispose();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }

    if (event.logicalKey != LogicalKeyboardKey.enter) {
      return KeyEventResult.ignored;
    }

    if (HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }

    _sendMessage();
    return KeyEventResult.handled;
  }

  void _onTextChanged() {
    final hasText = _textController.text.trim().isNotEmpty;
    if (hasText != _canSend) {
      setState(() {
        _canSend = hasText;
      });
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients ||
        _isLoading ||
        _isLoadingPreviousMessages ||
        !_hasMorePreviousMessages) {
      return;
    }

    final position = _scrollController.position;
    if (position.maxScrollExtent <= 0) {
      return;
    }

    final isNearTop =
        position.pixels >=
        position.maxScrollExtent - _loadPreviousMessagesScrollThreshold;
    if (isNearTop) {
      _loadPreviousMessages();
    }
  }

  void _loadPreviousMessages() {
    if (_isLoadingPreviousMessages || !_hasMorePreviousMessages) {
      return;
    }

    setState(() {
      _isLoadingPreviousMessages = true;
    });
    LoadPreviousMessagesRequest(
      roomId: widget.roomId,
      limit: _previousMessagesPageSize,
    ).sendSignalToRust();
  }

  void _loadPreviousMessagesIfViewportUnderfilled() {
    if (!_scrollController.hasClients ||
        _isLoading ||
        _isLoadingPreviousMessages ||
        !_hasMorePreviousMessages ||
        _viewportFillPreviousMessagesPageCount >=
            _viewportFillPreviousMessagesPageLimit) {
      return;
    }

    if (_scrollController.position.maxScrollExtent > 0) {
      return;
    }

    _viewportFillPreviousMessagesPageCount++;
    _loadPreviousMessages();
  }

  bool get _isNearBottom {
    if (!_scrollController.hasClients) {
      return true;
    }

    final position = _scrollController.position;
    return position.pixels <= position.minScrollExtent + 80;
  }

  void _sendMessage() {
    final text = _textController.text.trim();
    if (text.isEmpty) {
      return;
    }

    SendChatMessage(roomId: widget.roomId, body: text).sendSignalToRust();
    _textController.clear();
    _canSend = false;
    _inputFocusNode.requestFocus();
  }

  void _markLatestVisibleMessageAsRead(List<ChatMessage> messages) {
    if (messages.isEmpty) {
      return;
    }

    final latestMessageId = messages.last.id;
    if (_lastReadReceiptMessageId == latestMessageId) {
      return;
    }

    _lastReadReceiptMessageId = latestMessageId;
    MarkRoomAsRead(roomId: widget.roomId).sendSignalToRust();
  }

  void _openInviteUsers() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) =>
            InviteUsersPage(roomId: widget.roomId, roomName: widget.roomName),
      ),
    );
  }

  void _jumpToBottom() {
    if (!_scrollController.hasClients) {
      return;
    }
    _scrollController.jumpTo(_scrollController.position.minScrollExtent);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isTwoPane = MediaQuery.widthOf(context) >= kTwoPaneBreakpoint;

    if (isTwoPane &&
        widget.onEnterTwoPane != null &&
        !_hasHandledTwoPaneTransition) {
      _hasHandledTwoPaneTransition = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.onEnterTwoPane?.call();
        }
      });
    }

    return Scaffold(
      resizeToAvoidBottomInset: true,
      backgroundColor: colorScheme.surface,
      body: Material(
        color: colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        child: Column(
          children: [
            _ChatHeader(
              roomName: widget.roomName,
              onBack: widget.onBack,
              onInviteUsers: _openInviteUsers,
              onLeaveRoom: widget.onLeaveRoom,
              isLeaveRoomPending: widget.isLeaveRoomPending,
            ),
            Expanded(
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : _MessageList(
                      roomId: widget.roomId,
                      messages: _messages,
                      typingUsers: _typingUsers,
                      scrollController: _scrollController,
                      isLoadingPreviousMessages: _isLoadingPreviousMessages,
                      hasMorePreviousMessages: _hasMorePreviousMessages,
                    ),
            ),
            _ComposeBar(
              textController: _textController,
              focusNode: _inputFocusNode,
              canSend: _canSend,
              onSend: _sendMessage,
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatHeader extends StatelessWidget {
  final String roomName;
  final VoidCallback? onBack;
  final VoidCallback onInviteUsers;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeader({
    required this.roomName,
    required this.onInviteUsers,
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
              if (onBack != null)
                IconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: onBack,
                )
              else
                const SizedBox(width: 12),
              Expanded(
                child: Text(
                  roomName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              PopupMenuButton<_ChatRoomAction>(
                icon: const Icon(Icons.more_vert),
                onSelected: (action) {
                  switch (action) {
                    case _ChatRoomAction.inviteUsers:
                      onInviteUsers();
                    case _ChatRoomAction.leaveRoom:
                      onLeaveRoom?.call();
                  }
                },
                itemBuilder: (context) {
                  final colorScheme = Theme.of(context).colorScheme;

                  return [
                    const PopupMenuItem(
                      value: _ChatRoomAction.inviteUsers,
                      child: ListTile(
                        leading: Icon(Icons.person_add_alt_1_outlined),
                        title: Text('Invite users'),
                      ),
                    ),
                    if (onLeaveRoom != null) ...[
                      const PopupMenuDivider(),
                      PopupMenuItem(
                        value: _ChatRoomAction.leaveRoom,
                        enabled: !isLeaveRoomPending,
                        child: ListTile(
                          leading: Icon(Icons.logout, color: colorScheme.error),
                          title: Text(
                            isLeaveRoomPending
                                ? 'Leaving room...'
                                : 'Leave room',
                            style: TextStyle(color: colorScheme.error),
                          ),
                        ),
                      ),
                    ],
                  ];
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _ChatRoomAction { inviteUsers, leaveRoom }

class _MessageList extends StatelessWidget {
  final String roomId;
  final List<ChatMessage> messages;
  final List<String> typingUsers;
  final ScrollController scrollController;
  final bool isLoadingPreviousMessages;
  final bool hasMorePreviousMessages;

  const _MessageList({
    required this.roomId,
    required this.messages,
    required this.typingUsers,
    required this.scrollController,
    required this.isLoadingPreviousMessages,
    required this.hasMorePreviousMessages,
  });

  @override
  Widget build(BuildContext context) {
    final showHistoryStatus =
        isLoadingPreviousMessages || !hasMorePreviousMessages;

    return ListView.builder(
      controller: scrollController,
      reverse: true,
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      itemCount: messages.length + 1 + (showHistoryStatus ? 1 : 0),
      itemBuilder: (context, index) {
        if (index == 0) {
          return _TypingIndicator(typingUsers: typingUsers);
        }

        if (showHistoryStatus && index == messages.length + 1) {
          return _HistoryPaginationIndicator(
            isLoading: isLoadingPreviousMessages,
          );
        }

        final messageIndex = messages.length - index;
        final message = messages[messageIndex];

        if (message.isSystem) {
          return _SystemTimelineEvent(message: message);
        }

        final previousMessage = messageIndex > 0
            ? messages[messageIndex - 1]
            : null;
        final nextMessage = messageIndex < messages.length - 1
            ? messages[messageIndex + 1]
            : null;

        final isFirstInGroup =
            previousMessage == null ||
            previousMessage.isSystem ||
            previousMessage.senderId != message.senderId;
        final isLastInGroup =
            nextMessage == null ||
            nextMessage.isSystem ||
            nextMessage.senderId != message.senderId;

        return _MessageBubble(
          roomId: roomId,
          message: message,
          showSenderName: isFirstInGroup,
          showAvatar: !message.isMe && isFirstInGroup,
          isFirstInGroup: isFirstInGroup,
          isLastInGroup: isLastInGroup,
        );
      },
    );
  }
}

class _HistoryPaginationIndicator extends StatelessWidget {
  final bool isLoading;

  const _HistoryPaginationIndicator({required this.isLoading});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(
        child: isLoading
            ? SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: colorScheme.primary,
                ),
              )
            : Text(
                'Beginning of room',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w500,
                ),
              ),
      ),
    );
  }
}

class _SystemTimelineEvent extends StatelessWidget {
  final ChatMessage message;

  const _SystemTimelineEvent({required this.message});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 10),
      child: Center(
        child: Text(
          message.body,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w500,
            height: 1.35,
            fontStyle: FontStyle.normal,
          ),
        ),
      ),
    );
  }
}

class _TypingIndicator extends StatelessWidget {
  final List<String> typingUsers;

  const _TypingIndicator({required this.typingUsers});

  @override
  Widget build(BuildContext context) {
    final text = _buildTypingText();
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      alignment: Alignment.centerLeft,
      constraints: const BoxConstraints(minHeight: 36),
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: text == null
          ? const SizedBox.shrink()
          : Text(
              text,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
    );
  }

  String? _buildTypingText() {
    if (typingUsers.isEmpty) {
      return null;
    }
    if (typingUsers.length == 1) {
      return '${typingUsers[0]} is typing';
    }
    if (typingUsers.length == 2) {
      return '${typingUsers[0]} and ${typingUsers[1]} are typing';
    }
    return '${typingUsers[0]}, ${typingUsers[1]}, and ${typingUsers.length - 2} more are typing';
  }
}

class _MessageBubble extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final bool showSenderName;
  final bool showAvatar;
  final bool isFirstInGroup;
  final bool isLastInGroup;

  const _MessageBubble({
    required this.roomId,
    required this.message,
    required this.showSenderName,
    required this.showAvatar,
    required this.isFirstInGroup,
    required this.isLastInGroup,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMe = message.isMe;

    final bubbleColor = isMe
        ? colorScheme.primary
        : colorScheme.surfaceContainerHigh;
    final textColor = isMe ? colorScheme.onPrimary : colorScheme.onSurface;

    final outerTopSpacing = isFirstInGroup ? 12.0 : 2.0;
    const avatarSlotWidth = 32.0;
    const avatarBubbleGap = 4.0;
    final senderLeftInset = avatarSlotWidth + avatarBubbleGap;

    return Padding(
      padding: EdgeInsets.only(top: outerTopSpacing),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: isMe
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        children: [
          if (!isMe)
            SizedBox(
              width: avatarSlotWidth,
              child: showAvatar
                  ? Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: _ParticipantAvatar(
                        roomId: roomId,
                        name: message.senderName,
                        avatarUrl: message.senderAvatarUrl,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          if (!isMe) const SizedBox(width: avatarBubbleGap),
          Flexible(
            child: Column(
              crossAxisAlignment: isMe
                  ? CrossAxisAlignment.end
                  : CrossAxisAlignment.start,
              children: [
                if (showSenderName && !isMe)
                  Padding(
                    padding: EdgeInsets.only(
                      left: showAvatar ? 0 : senderLeftInset,
                      bottom: 4,
                    ),
                    child: Text(
                      message.senderName,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                if (showSenderName && isMe)
                  Padding(
                    padding: const EdgeInsets.only(right: 12, bottom: 4),
                    child: Text(
                      message.senderName,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final availableWidth = constraints.maxWidth.isFinite
                        ? constraints.maxWidth
                        : MediaQuery.widthOf(context);
                    final maxBubbleWidth = availableWidth * 0.72;

                    return ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: bubbleColor,
                          borderRadius: _bubbleRadius(),
                        ),
                        child: Text(
                          message.body,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(color: textColor, height: 1.3),
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  BorderRadius _bubbleRadius() {
    const radius = Radius.circular(12);
    return const BorderRadius.all(radius);
  }
}

class _ParticipantAvatar extends StatelessWidget {
  final String roomId;
  final String name;
  final String? avatarUrl;

  const _ParticipantAvatar({
    required this.roomId,
    required this.name,
    required this.avatarUrl,
  });

  @override
  Widget build(BuildContext context) {
    return Avatar(name: name, avatarUrl: avatarUrl, roomId: roomId, radius: 14);
  }
}

class _ComposeBar extends StatelessWidget {
  final TextEditingController textController;
  final FocusNode focusNode;
  final bool canSend;
  final VoidCallback onSend;

  const _ComposeBar({
    required this.textController,
    required this.focusNode,
    required this.canSend,
    required this.onSend,
  });

  void _showAttachmentMenu(BuildContext context) {
    final renderBox = context.findRenderObject() as RenderBox;
    final offset = renderBox.localToGlobal(Offset.zero);

    showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        offset.dx,
        offset.dy - 220,
        offset.dx + renderBox.size.width,
        offset.dy,
      ),
      items: const [
        PopupMenuItem(
          value: 'image',
          child: _AttachmentMenuItem(
            icon: Icons.image_outlined,
            label: 'Image',
          ),
        ),
        PopupMenuItem(
          value: 'video',
          child: _AttachmentMenuItem(
            icon: Icons.videocam_outlined,
            label: 'Video',
          ),
        ),
        PopupMenuItem(
          value: 'file',
          child: _AttachmentMenuItem(
            icon: Icons.insert_drive_file_outlined,
            label: 'File',
          ),
        ),
        PopupMenuItem(
          value: 'camera',
          child: _AttachmentMenuItem(
            icon: Icons.photo_camera_outlined,
            label: 'Camera',
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surface,
        border: Border(
          top: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Builder(
                builder: (buttonContext) => IconButton.filledTonal(
                  onPressed: () => _showAttachmentMenu(buttonContext),
                  icon: const Icon(Icons.add),
                  visualDensity: VisualDensity.compact,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Container(
                  constraints: const BoxConstraints(minHeight: 48),
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(28),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: TextField(
                          controller: textController,
                          focusNode: focusNode,
                          minLines: 1,
                          maxLines: 3,
                          keyboardType: TextInputType.multiline,
                          textInputAction: TextInputAction.newline,
                          decoration: InputDecoration(
                            hintText: 'Write a message',
                            border: InputBorder.none,
                            isCollapsed: true,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 14,
                            ),
                            hintStyle: TextStyle(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                          style: Theme.of(
                            context,
                          ).textTheme.bodyLarge?.copyWith(height: 1.3),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(right: 2),
                        child: IconButton(
                          onPressed: canSend ? onSend : null,
                          icon: const Icon(Icons.arrow_upward_rounded),
                          style: IconButton.styleFrom(
                            backgroundColor: canSend
                                ? colorScheme.primary
                                : Colors.transparent,
                            foregroundColor: canSend
                                ? colorScheme.onPrimary
                                : colorScheme.onSurfaceVariant,
                            disabledForegroundColor:
                                colorScheme.onSurfaceVariant,
                            minimumSize: const Size(40, 40),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AttachmentMenuItem extends StatelessWidget {
  final IconData icon;
  final String label;

  const _AttachmentMenuItem({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [Icon(icon, size: 20), const SizedBox(width: 12), Text(label)],
    );
  }
}
