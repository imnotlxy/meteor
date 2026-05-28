import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:meteor/constants/layout.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/pages/invite_users_page.dart';
import 'package:meteor/pages/room_members_page.dart';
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
  final ImagePicker _imagePicker = ImagePicker();
  static const int _defaultPreviousMessagesPageSize = 80;
  static const int _expandedPreviousMessagesPageSize = 100;
  static const int _viewportFillPreviousMessagesPageLimit = 4;
  static const int _initialPreviousMessagesTargetBacklog = 120;
  static const int _maxPreviousMessagesTargetBacklog = 1024;
  static const double _previousMessagesHighWatermarkMultiplier = 1.5;
  static const double _historyBoundaryViewportFraction = 0.25;
  static const Duration _previousMessagesBacklogGrowthCooldown = Duration(
    seconds: 4,
  );

  late final FocusNode _inputFocusNode;
  late final StreamSubscription _messagesSubscription;
  late final StreamSubscription _messagesDiffSubscription;
  late final StreamSubscription _loadPreviousMessagesSubscription;
  late final StreamSubscription _deleteMessageSubscription;
  List<ChatMessage> _messages = [];
  List<String> _typingUsers = [];
  String? _lastReadReceiptMessageId;
  bool _canSend = false;
  bool _hasHandledTwoPaneTransition = false;
  bool _isLoading = true;
  bool _isLoadingPreviousMessages = false;
  bool _hasMorePreviousMessages = true;
  int _viewportFillPreviousMessagesPageCount = 0;
  int _previousMessagesTargetBacklog = _initialPreviousMessagesTargetBacklog;
  bool _isFillingPreviousMessagesBacklog = false;
  bool _queuedPreviousMessagesLoad = false;
  bool _isPickingImages = false;
  DateTime? _lastPreviousMessagesBacklogGrowthAt;
  int _messageExtentRevision = 0;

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
        _messageExtentRevision++;
        _typingUsers = response.typingUsers;
        _isLoading = false;
      });
      _markLatestLoadedMessageAsRead();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        if (shouldJumpToBottom) {
          _jumpToBottom();
        }
        _loadPreviousMessagesIfViewportUnderfilled();
        _ensurePreviousMessagesBacklog(fillToHighWatermark: true);
      });
    });
    _messagesDiffSubscription = ChatMessagesDiffResponse.rustSignalStream
        .listen((signalPack) {
          final response = signalPack.message;
          if (!mounted || response.roomId != widget.roomId) {
            return;
          }

          final shouldJumpToBottom =
              response.kind == ChatMessagesDiffKind.append && _isNearBottom;
          setState(() {
            _applyChatMessagesDiff(response);
            _typingUsers = response.typingUsers;
            _isLoading = false;
          });
          _markLatestLoadedMessageAsRead();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) {
              return;
            }
            if (shouldJumpToBottom) {
              _jumpToBottom();
            }
            _loadPreviousMessagesIfViewportUnderfilled();
            _ensurePreviousMessagesBacklog(fillToHighWatermark: true);
          });
        });
    _loadPreviousMessagesSubscription = LoadPreviousMessagesResponse
        .rustSignalStream
        .listen((signalPack) {
          final response = signalPack.message;
          if (!mounted || response.roomId != widget.roomId) {
            return;
          }

          final shouldContinueBacklogFill =
              response.success &&
              !response.reachedStart &&
              (_queuedPreviousMessagesLoad ||
                  _isFillingPreviousMessagesBacklog);
          _queuedPreviousMessagesLoad = false;

          setState(() {
            _isLoadingPreviousMessages = false;
            if (response.success && response.reachedStart) {
              _hasMorePreviousMessages = false;
              _isFillingPreviousMessagesBacklog = false;
            }
          });
          if (response.success) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) {
                _loadPreviousMessagesIfViewportUnderfilled();
                if (shouldContinueBacklogFill) {
                  _ensurePreviousMessagesBacklog(fillToHighWatermark: true);
                }
              }
            });
          }

          if (!response.success) {
            _isFillingPreviousMessagesBacklog = false;
            final error = response.error ?? 'Failed to load previous messages';
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(error)));
          }
        });
    _deleteMessageSubscription = DeleteChatMessageResponse.rustSignalStream
        .listen((signalPack) {
          final response = signalPack.message;
          if (!mounted ||
              response.roomId != widget.roomId ||
              response.success) {
            return;
          }

          final error = response.error ?? 'Failed to delete message';
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(error)));
        });
    RequestChatMessages(roomId: widget.roomId).sendSignalToRust();
  }

  @override
  void dispose() {
    _messagesSubscription.cancel();
    _messagesDiffSubscription.cancel();
    _loadPreviousMessagesSubscription.cancel();
    _deleteMessageSubscription.cancel();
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

  void _applyChatMessagesDiff(ChatMessagesDiffResponse response) {
    final messages = response.messages
        .map((message) => message.toUiModel())
        .toList();

    switch (response.kind) {
      case ChatMessagesDiffKind.reset:
        _messages = messages;
        _messageExtentRevision++;
      case ChatMessagesDiffKind.clear:
        _messages = [];
        _messageExtentRevision++;
      case ChatMessagesDiffKind.prepend:
        _messages.insertAll(0, messages);
        _messageExtentRevision++;
      case ChatMessagesDiffKind.append:
        _messages.addAll(messages);
        _messageExtentRevision++;
      case ChatMessagesDiffKind.insert:
        if (response.index <= _messages.length) {
          _messages.insertAll(response.index, messages);
          _messageExtentRevision++;
        }
      case ChatMessagesDiffKind.set:
        if (messages.isNotEmpty && response.index < _messages.length) {
          _messages[response.index] = messages.first;
          _messageExtentRevision++;
        }
      case ChatMessagesDiffKind.remove:
        if (_removeMessagesAt(response.index, response.length)) {
          _messageExtentRevision++;
        }
      case ChatMessagesDiffKind.truncate:
        if (response.length < _messages.length) {
          _messages = _messages.take(response.length).toList();
          _messageExtentRevision++;
        }
    }
  }

  bool _removeMessagesAt(int index, int length) {
    if (length <= 0 || index >= _messages.length) {
      return false;
    }

    final end = (index + length).clamp(index, _messages.length);
    _messages.removeRange(index, end);
    return end > index;
  }

  void _onScroll() {
    if (!_scrollController.hasClients ||
        _isLoading ||
        !_hasMorePreviousMessages) {
      return;
    }

    final position = _scrollController.position;
    if (position.maxScrollExtent <= 0) {
      return;
    }

    if (_isAtHistoryBoundary) {
      _growPreviousMessagesTargetBacklog();
    }

    final estimatedMessagesBeforeViewport =
        _estimatedPreviousMessagesBeforeViewport();
    if (estimatedMessagesBeforeViewport == null ||
        estimatedMessagesBeforeViewport < _previousMessagesTargetBacklog) {
      _isFillingPreviousMessagesBacklog = true;
      _loadPreviousMessages(queueIfBusy: true);
    }
  }

  void _loadPreviousMessages({bool queueIfBusy = false}) {
    if (_isLoadingPreviousMessages) {
      if (queueIfBusy) {
        _queuedPreviousMessagesLoad = true;
      }
      return;
    }

    if (!_hasMorePreviousMessages) {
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

  int get _previousMessagesPageSize {
    if (_previousMessagesTargetBacklog >= 512) {
      return _expandedPreviousMessagesPageSize;
    }

    return _defaultPreviousMessagesPageSize;
  }

  void _ensurePreviousMessagesBacklog({required bool fillToHighWatermark}) {
    if (!_scrollController.hasClients ||
        _isLoading ||
        !_hasMorePreviousMessages) {
      return;
    }

    final estimatedMessagesBeforeViewport =
        _estimatedPreviousMessagesBeforeViewport();
    if (estimatedMessagesBeforeViewport == null) {
      return;
    }

    final targetBacklog = fillToHighWatermark
        ? _previousMessagesTargetBacklog *
              _previousMessagesHighWatermarkMultiplier
        : _previousMessagesTargetBacklog.toDouble();
    if (estimatedMessagesBeforeViewport >= targetBacklog) {
      if (fillToHighWatermark) {
        _isFillingPreviousMessagesBacklog = false;
      }
      return;
    }

    _isFillingPreviousMessagesBacklog = true;
    _loadPreviousMessages(queueIfBusy: true);
  }

  double? _estimatedPreviousMessagesBeforeViewport() {
    if (!_scrollController.hasClients || _messages.isEmpty) {
      return null;
    }

    final position = _scrollController.position;
    final scrollableExtent =
        position.maxScrollExtent - position.minScrollExtent;
    if (scrollableExtent <= 0) {
      return 0;
    }

    final averageMessageExtent = scrollableExtent / _messages.length;
    if (averageMessageExtent <= 0) {
      return null;
    }

    final distanceToHistoryBoundary =
        position.maxScrollExtent - position.pixels;
    return distanceToHistoryBoundary.clamp(0, double.infinity) /
        averageMessageExtent;
  }

  bool get _isAtHistoryBoundary {
    if (!_scrollController.hasClients) {
      return false;
    }

    final position = _scrollController.position;
    final boundaryThreshold =
        position.viewportDimension * _historyBoundaryViewportFraction;
    return position.maxScrollExtent - position.pixels <= boundaryThreshold;
  }

  void _growPreviousMessagesTargetBacklog() {
    if (_previousMessagesTargetBacklog >= _maxPreviousMessagesTargetBacklog) {
      return;
    }

    final now = DateTime.now();
    final lastGrowthAt = _lastPreviousMessagesBacklogGrowthAt;
    if (lastGrowthAt != null &&
        now.difference(lastGrowthAt) < _previousMessagesBacklogGrowthCooldown) {
      return;
    }

    _lastPreviousMessagesBacklogGrowthAt = now;
    _previousMessagesTargetBacklog = (_previousMessagesTargetBacklog * 2).clamp(
      _initialPreviousMessagesTargetBacklog,
      _maxPreviousMessagesTargetBacklog,
    );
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
    _loadPreviousMessages(queueIfBusy: true);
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

  Future<void> _pickAndSendImages() async {
    if (_isPickingImages) {
      return;
    }

    setState(() {
      _isPickingImages = true;
    });

    try {
      final images = await _imagePicker.pickMultiImage();
      for (final image in images) {
        final bytes = await image.readAsBytes();
        final imageSize = await _decodeImageSize(bytes);
        SendChatImage(
          roomId: widget.roomId,
          fileName: _imageFileName(image),
          mimeType: _imageMimeType(image),
          bytes: bytes,
          width: imageSize?.width.round() ?? 0,
          height: imageSize?.height.round() ?? 0,
        ).sendSignalToRust();
      }
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to send image: $error')));
    } finally {
      if (mounted) {
        setState(() {
          _isPickingImages = false;
        });
      }
    }
  }

  Future<Size?> _decodeImageSize(Uint8List bytes) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        return Size(descriptor.width.toDouble(), descriptor.height.toDouble());
      } finally {
        descriptor.dispose();
      }
    } catch (_) {
      return null;
    } finally {
      buffer.dispose();
    }
  }

  String _imageFileName(XFile image) {
    final name = image.name.trim();
    if (name.isNotEmpty) {
      return name;
    }

    final pathSegments = image.path.split(RegExp(r'[/\\]'));
    final pathName = pathSegments.isEmpty ? '' : pathSegments.last.trim();
    if (pathName.isNotEmpty) {
      return pathName;
    }

    return 'image.jpg';
  }

  String _imageMimeType(XFile image) {
    final mimeType = image.mimeType;
    if (mimeType != null && mimeType.startsWith('image/')) {
      return mimeType;
    }

    final name = _imageFileName(image).toLowerCase();
    if (name.endsWith('.png')) {
      return 'image/png';
    }
    if (name.endsWith('.gif')) {
      return 'image/gif';
    }
    if (name.endsWith('.webp')) {
      return 'image/webp';
    }
    if (name.endsWith('.bmp')) {
      return 'image/bmp';
    }

    return 'image/jpeg';
  }

  void _markLatestLoadedMessageAsRead() {
    if (_messages.isEmpty) {
      return;
    }

    final latestMessageId = _messages.last.id;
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

  void _openRoomMembers() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) =>
            RoomMembersPage(roomId: widget.roomId, roomName: widget.roomName),
      ),
    );
  }

  void _openImageGallery(ChatMessage message) {
    final images = _messages
        .where((message) => message.hasImage)
        .map(_GalleryImageItem.fromMessage)
        .toList(growable: false);
    if (images.isEmpty) {
      return;
    }

    final initialIndex = images.indexWhere(
      (image) => image.messageId == message.id,
    );
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => _ImageGalleryPage(
          roomId: widget.roomId,
          images: images,
          initialIndex: initialIndex < 0 ? 0 : initialIndex,
        ),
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
              onViewMembers: _openRoomMembers,
              onLeaveRoom: widget.onLeaveRoom,
              isLeaveRoomPending: widget.isLeaveRoomPending,
            ),
            Expanded(
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : _MessageList(
                      roomId: widget.roomId,
                      messages: _messages,
                      extentRevision: _messageExtentRevision,
                      typingUsers: _typingUsers,
                      scrollController: _scrollController,
                      isLoadingPreviousMessages: _isLoadingPreviousMessages,
                      hasMorePreviousMessages: _hasMorePreviousMessages,
                      onOpenImage: _openImageGallery,
                    ),
            ),
            _ComposeBar(
              textController: _textController,
              focusNode: _inputFocusNode,
              canSend: _canSend,
              isPickingImages: _isPickingImages,
              onSend: _sendMessage,
              onPickImages: _pickAndSendImages,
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
  final VoidCallback onViewMembers;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;

  const _ChatHeader({
    required this.roomName,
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
                    case _ChatRoomAction.viewMembers:
                      onViewMembers();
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
                      value: _ChatRoomAction.viewMembers,
                      child: ListTile(
                        leading: Icon(Icons.group_outlined),
                        title: Text('Members'),
                      ),
                    ),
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

enum _ChatRoomAction { viewMembers, inviteUsers, leaveRoom }

enum _MessageContextAction { copy, delete }

class _MessageList extends StatefulWidget {
  final String roomId;
  final List<ChatMessage> messages;
  final int extentRevision;
  final List<String> typingUsers;
  final ScrollController scrollController;
  final bool isLoadingPreviousMessages;
  final bool hasMorePreviousMessages;
  final ValueChanged<ChatMessage> onOpenImage;

  const _MessageList({
    required this.roomId,
    required this.messages,
    required this.extentRevision,
    required this.typingUsers,
    required this.scrollController,
    required this.isLoadingPreviousMessages,
    required this.hasMorePreviousMessages,
    required this.onOpenImage,
  });

  @override
  State<_MessageList> createState() => _MessageListState();
}

class _MessageListState extends State<_MessageList> {
  static const int _preloadedScreensCount = 4;
  static const double _viewportMaterializedCacheScreens = 0;
  static const Duration _textWarmupFrameBudget = Duration(milliseconds: 4);
  static const EdgeInsets _viewportPadding = EdgeInsets.fromLTRB(12, 8, 12, 12);

  final _HistoryGeometry _geometry = _HistoryGeometry();
  final _HistoryExtentEstimator _extentEstimator = _HistoryExtentEstimator();
  final ListQueue<_PendingMessageTextLayout> _pendingTextLayouts = ListQueue();
  ViewportOffset? _viewportOffset;
  double _viewportHeight = 0;
  int _visibleFirstIndex = 0;
  int _visibleLastIndex = -1;
  int _materializedFirstIndex = 0;
  int _materializedLastIndex = -1;
  int _preparedFirstIndex = 0;
  int _preparedLastIndex = -1;
  bool _textWarmupScheduled = false;
  bool _viewportMaintenanceScheduled = false;
  double _lastMaxBubbleWidth = 0;
  _MessageTextStyles? _lastMessageTextStyles;
  TextScaler? _lastTextScaler;
  Locale? _lastLocale;
  TextDirection? _lastTextDirection;

  @override
  void initState() {
    super.initState();
    _geometry.addListener(_handleGeometryChanged);
  }

  @override
  void dispose() {
    _viewportOffset?.removeListener(_handleViewportOffsetChanged);
    _geometry.removeListener(_handleGeometryChanged);
    _geometry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showHistoryStatus =
        widget.isLoadingPreviousMessages || !widget.hasMorePreviousMessages;

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.widthOf(context);
        final contentWidth = (availableWidth - _viewportPadding.horizontal)
            .clamp(0, double.infinity)
            .toDouble();
        final maxBubbleWidth = contentWidth * 0.72;
        _extentEstimator.updateContext(
          context: context,
          contentWidth: contentWidth,
          maxBubbleWidth: maxBubbleWidth,
        );
        final messageTextStyles = _MessageTextStyles.fromContext(context);
        final itemCount = _itemCount(showHistoryStatus);
        _geometry.configure(
          itemCount: itemCount,
          resetToken: Object.hash(
            widget.extentRevision,
            showHistoryStatus,
            _extentEstimator.layoutFingerprint,
          ),
          estimateExtent: (index) =>
              _estimateExtentForIndex(index, showHistoryStatus),
        );

        return Scrollable(
          controller: widget.scrollController,
          axisDirection: AxisDirection.up,
          physics: const BouncingScrollPhysics(),
          viewportBuilder: (context, offset) => _buildViewport(
            context,
            constraints,
            offset,
            showHistoryStatus,
            maxBubbleWidth,
            messageTextStyles,
          ),
        );
      },
    );
  }

  Widget _buildViewport(
    BuildContext context,
    BoxConstraints constraints,
    ViewportOffset offset,
    bool showHistoryStatus,
    double maxBubbleWidth,
    _MessageTextStyles messageTextStyles,
  ) {
    _attachViewportOffset(offset);
    final viewportHeight = constraints.maxHeight.isFinite
        ? constraints.maxHeight
        : MediaQuery.heightOf(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.maybeLocaleOf(context);
    final textDirection = Directionality.of(context);
    _lastMaxBubbleWidth = maxBubbleWidth;
    _lastMessageTextStyles = messageTextStyles;
    _lastTextScaler = textScaler;
    _lastLocale = locale;
    _lastTextDirection = textDirection;
    final viewportHeightChanged = _viewportHeight != viewportHeight;
    if (viewportHeightChanged) {
      _viewportHeight = viewportHeight;
    }
    final visibleRangeUpdate = _refreshVisibleRange(
      viewportHeight: viewportHeight,
      notify: false,
    );
    if (viewportHeightChanged ||
        visibleRangeUpdate.visibleRangeChanged ||
        _visibleFirstIndex > _visibleLastIndex ||
        _preparedFirstIndex > _preparedLastIndex) {
      _scheduleViewportMaintenance();
    }

    final children = <Widget>[];
    if (_materializedFirstIndex <= _materializedLastIndex &&
        _geometry.itemCount > 0) {
      final pixels = _effectiveScrollPixels(viewportHeight: viewportHeight);
      final viewportFirstIndex = _geometry.indexAtOffset(pixels);
      final viewportLastIndex = _geometry.indexAtOffset(
        pixels + viewportHeight,
      );
      final firstIndex = _materializedFirstIndex.clamp(
        0,
        _geometry.itemCount - 1,
      );
      final lastIndex = _materializedLastIndex.clamp(
        firstIndex,
        _geometry.itemCount - 1,
      );

      for (var index = firstIndex; index <= lastIndex; index++) {
        if (!_shouldBuildMaterializedIndex(
          index,
          viewportFirstIndex,
          viewportLastIndex,
        )) {
          continue;
        }

        final messageMetrics = _messageMetricsForViewportIndex(index);
        children.add(
          _HistoryViewportItem(
            key: _viewportItemKey(
              index,
              showHistoryStatus,
              messageMetrics?.message,
            ),
            index: index,
            child: _buildItem(
              index,
              showHistoryStatus,
              maxBubbleWidth,
              messageTextStyles,
              messageMetrics,
            ),
          ),
        );
      }
    }

    return _HistoryViewport(
      offset: offset,
      geometry: _geometry,
      cacheExtent: _materializedCacheExtent,
      preparedFirstIndex: _preparedFirstIndex,
      preparedLastIndex: _preparedLastIndex,
      children: children,
    );
  }

  double get _preparedCacheExtent => _viewportHeight * _preloadedScreensCount;

  double get _materializedCacheExtent =>
      _viewportHeight * _viewportMaterializedCacheScreens;

  bool _shouldBuildMaterializedIndex(
    int index,
    int viewportFirstIndex,
    int viewportLastIndex,
  ) {
    if (index >= viewportFirstIndex && index <= viewportLastIndex) {
      return true;
    }

    return _preparedFirstIndex <= _preparedLastIndex &&
        index >= _preparedFirstIndex &&
        index <= _preparedLastIndex;
  }

  double _effectiveScrollPixels({double? viewportHeight}) {
    final offset = _viewportOffset;
    final pixels = offset != null && offset.hasPixels ? offset.pixels : 0.0;
    final height = viewportHeight ?? _viewportHeight;
    if (height <= 0 || _geometry.itemCount <= 0) {
      return pixels.clamp(0.0, double.infinity).toDouble();
    }

    final max = (_geometry.estimatedTotalExtent - height).clamp(
      0.0,
      double.infinity,
    );
    return pixels.clamp(0.0, max).toDouble();
  }

  Key _viewportItemKey(
    int index,
    bool showHistoryStatus,
    ChatMessage? message,
  ) {
    if (message != null) {
      return ValueKey('history-message-${message.id}');
    }
    if (index == 0) {
      return const ValueKey('history-bottom-padding');
    }
    if (index == 1) {
      return const ValueKey('history-typing');
    }
    if (showHistoryStatus && index == _historyIndex()) {
      return const ValueKey('history-pagination');
    }
    if (index == _topPaddingIndex(showHistoryStatus)) {
      return const ValueKey('history-top-padding');
    }
    return ValueKey('history-item-$index');
  }

  void _updatePreparedTextLayouts({
    required double maxBubbleWidth,
    required _MessageTextStyles textStyles,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
  }) {
    if (_visibleFirstIndex > _visibleLastIndex) {
      return;
    }

    final pending = <_PendingMessageTextLayout>[];

    for (var index = _visibleFirstIndex; index <= _visibleLastIndex; index++) {
      final request = _textLayoutRequestForIndex(
        index: index,
        maxBubbleWidth: maxBubbleWidth,
        textStyles: textStyles,
        textScaler: textScaler,
        locale: locale,
        textDirection: textDirection,
      );
      if (request == null) {
        continue;
      }

      if (_isTextLayoutCached(request)) {
        _recordTextLayoutExtent(request);
      } else {
        pending.add(request);
      }
    }

    pending.sort(
      (a, b) => _distanceFromViewport(
        a.index,
      ).compareTo(_distanceFromViewport(b.index)),
    );
    _pendingTextLayouts
      ..clear()
      ..addAll(pending);
    _scheduleTextWarmup();
  }

  void _seedPreparedViewportIfNeeded({
    required double maxBubbleWidth,
    required _MessageTextStyles textStyles,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
  }) {
    if (_preparedFirstIndex <= _preparedLastIndex) {
      return;
    }

    final pixels = _effectiveScrollPixels();
    final viewportFirstIndex = _geometry.indexAtOffset(pixels);
    final viewportLastIndex = _geometry.indexAtOffset(pixels + _viewportHeight);

    for (var index = viewportFirstIndex; index <= viewportLastIndex; index++) {
      final request = _textLayoutRequestForIndex(
        index: index,
        maxBubbleWidth: maxBubbleWidth,
        textStyles: textStyles,
        textScaler: textScaler,
        locale: locale,
        textDirection: textDirection,
      );
      if (request != null) {
        _recordTextLayoutExtent(request);
      }
    }
  }

  void _updatePreparedRange({
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required double maxBubbleWidth,
    required _MessageTextStyles textStyles,
  }) {
    if (_geometry.itemCount <= 0) {
      _preparedFirstIndex = 0;
      _preparedLastIndex = -1;
      return;
    }

    final pixels = _effectiveScrollPixels();
    final viewportFirstIndex = _geometry.indexAtOffset(pixels);
    final viewportLastIndex = _geometry.indexAtOffset(pixels + _viewportHeight);
    final anchor =
        _preparedFirstIndex <= _preparedLastIndex &&
            viewportFirstIndex >= _preparedFirstIndex &&
            viewportLastIndex <= _preparedLastIndex
        ? viewportFirstIndex
        : _nearestPreparedIndex(
            viewportFirstIndex,
            viewportLastIndex,
            maxBubbleWidth,
            textStyles,
            textScaler,
            locale,
            textDirection,
          );
    if (anchor == null) {
      _preparedFirstIndex = 0;
      _preparedLastIndex = -1;
      return;
    }

    var first = anchor;
    while (first > 0 &&
        _isIndexPrepared(
          first - 1,
          maxBubbleWidth,
          textStyles,
          textScaler,
          locale,
          textDirection,
        )) {
      first--;
    }

    var last = anchor;
    while (last + 1 < _geometry.itemCount &&
        _isIndexPrepared(
          last + 1,
          maxBubbleWidth,
          textStyles,
          textScaler,
          locale,
          textDirection,
        )) {
      last++;
    }

    _preparedFirstIndex = first;
    _preparedLastIndex = last;
  }

  int? _nearestPreparedIndex(
    int firstIndex,
    int lastIndex,
    double maxBubbleWidth,
    _MessageTextStyles textStyles,
    TextScaler textScaler,
    Locale? locale,
    TextDirection textDirection,
  ) {
    for (var index = firstIndex; index <= lastIndex; index++) {
      if (_isIndexPrepared(
        index,
        maxBubbleWidth,
        textStyles,
        textScaler,
        locale,
        textDirection,
      )) {
        return index;
      }
    }

    if (_preparedFirstIndex <= _preparedLastIndex) {
      if (lastIndex < _preparedFirstIndex) {
        return _preparedFirstIndex;
      }
      if (firstIndex > _preparedLastIndex) {
        return _preparedLastIndex;
      }
      return firstIndex.clamp(_preparedFirstIndex, _preparedLastIndex);
    }

    return null;
  }

  bool _isIndexPrepared(
    int index,
    double maxBubbleWidth,
    _MessageTextStyles textStyles,
    TextScaler textScaler,
    Locale? locale,
    TextDirection textDirection,
  ) {
    final request = _textLayoutRequestForIndex(
      index: index,
      maxBubbleWidth: maxBubbleWidth,
      textStyles: textStyles,
      textScaler: textScaler,
      locale: locale,
      textDirection: textDirection,
    );
    return request == null || _isTextLayoutCached(request);
  }

  _PendingMessageTextLayout? _textLayoutRequestForIndex({
    required int index,
    required double maxBubbleWidth,
    required _MessageTextStyles textStyles,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
  }) {
    final metrics = _messageMetricsForViewportIndex(index);
    if (metrics == null) {
      return null;
    }

    final message = metrics.message;
    final bodyMaxWidth =
        (maxBubbleWidth - _HistoryExtentEstimator._bubbleHorizontalPadding)
            .clamp(0.0, double.infinity)
            .toDouble();
    final systemMaxWidth =
        (_extentEstimator.contentWidth -
                _HistoryExtentEstimator._systemHorizontalPadding)
            .clamp(0.0, double.infinity)
            .toDouble();
    final bodyStyle = _messageBodyStyleForMessage(
      message,
      message.isMe
          ? textStyles.outgoingBodyStyle
          : textStyles.incomingBodyStyle,
    );

    return _PendingMessageTextLayout(
      index: index,
      message: message,
      isFirstInGroup: metrics.isFirstInGroup,
      showAvatar: !message.isMe && metrics.isFirstInGroup,
      bodyStyle: bodyStyle,
      senderStyle: textStyles.senderStyle,
      systemStyle: textStyles.systemStyle,
      textScaler: textScaler,
      locale: locale,
      textDirection: textDirection,
      bodyMaxWidth: bodyMaxWidth,
      bubbleMaxWidth: maxBubbleWidth,
      senderMaxWidth: message.isMe
          ? maxBubbleWidth - _HistoryExtentEstimator._senderMeRightPadding
          : maxBubbleWidth,
      systemMaxWidth: systemMaxWidth,
    );
  }

  bool _isTextLayoutCached(_PendingMessageTextLayout request) {
    final cache = _MessageParagraphCache.instance;
    final message = request.message;
    if (message.isSystem) {
      return cache.contains(
        cacheId: 'system-${message.id}',
        text: message.body,
        style: request.systemStyle,
        textScaler: request.textScaler,
        locale: request.locale,
        textDirection: request.textDirection,
        textAlign: TextAlign.center,
        maxWidth: request.systemMaxWidth,
      );
    }

    if (_shouldLayoutMessageBody(message)) {
      final bodyReady = cache.contains(
        cacheId: message.id,
        text: message.body,
        formattedText: message.formattedBody,
        style: request.bodyStyle,
        textScaler: request.textScaler,
        locale: request.locale,
        textDirection: request.textDirection,
        textAlign: TextAlign.start,
        maxWidth: request.bodyMaxWidth,
      );
      if (!bodyReady) {
        return false;
      }
    }
    if (!request.isFirstInGroup) {
      return true;
    }
    return cache.contains(
      cacheId: 'sender-${message.id}',
      text: message.senderName,
      style: request.senderStyle,
      textScaler: request.textScaler,
      locale: request.locale,
      textDirection: request.textDirection,
      textAlign: TextAlign.start,
      maxWidth: request.senderMaxWidth,
    );
  }

  void _recordTextLayoutExtent(_PendingMessageTextLayout request) {
    final cache = _MessageParagraphCache.instance;
    final message = request.message;
    if (message.isSystem) {
      final layout = cache.obtain(
        cacheId: 'system-${message.id}',
        text: message.body,
        style: request.systemStyle,
        textScaler: request.textScaler,
        locale: request.locale,
        textDirection: request.textDirection,
        textAlign: TextAlign.center,
        maxWidth: request.systemMaxWidth,
      );
      _geometry.recordMeasuredExtent(
        request.index,
        layout.height + 20,
        notify: false,
      );
      return;
    }

    final bodyLayout = _shouldLayoutMessageBody(message)
        ? cache.obtain(
            cacheId: message.id,
            text: message.body,
            formattedText: message.formattedBody,
            style: request.bodyStyle,
            textScaler: request.textScaler,
            locale: request.locale,
            textDirection: request.textDirection,
            textAlign: TextAlign.start,
            maxWidth: request.bodyMaxWidth,
          )
        : null;
    final senderLayout = request.isFirstInGroup
        ? cache.obtain(
            cacheId: 'sender-${message.id}',
            text: message.senderName,
            style: request.senderStyle,
            textScaler: request.textScaler,
            locale: request.locale,
            textDirection: request.textDirection,
            textAlign: TextAlign.start,
            maxWidth: request.senderMaxWidth,
          )
        : null;
    _geometry.recordMeasuredExtent(
      request.index,
      _preparedMessageExtent(
        bodyLayout: bodyLayout,
        message: message,
        bodyMaxWidth: request.bodyMaxWidth,
        bubbleMaxWidth: request.bubbleMaxWidth,
        senderLayout: senderLayout,
        showSenderName: request.isFirstInGroup,
        showAvatar: request.showAvatar,
      ),
      notify: false,
    );
  }

  double _distanceFromViewport(int index) {
    final viewportTop = _effectiveScrollPixels();
    final viewportBottom = viewportTop + _viewportHeight;
    final itemTop = _geometry.offsetOf(index);
    final itemBottom = _geometry.offsetOf(index + 1);
    if (itemBottom < viewportTop) {
      return viewportTop - itemBottom;
    }
    if (itemTop > viewportBottom) {
      return itemTop - viewportBottom;
    }
    return 0;
  }

  void _scheduleTextWarmup() {
    if (_textWarmupScheduled || _pendingTextLayouts.isEmpty) {
      return;
    }

    _textWarmupScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _runTextWarmupBatch();
    });
  }

  void _runTextWarmupBatch() {
    _textWarmupScheduled = false;
    if (!mounted) {
      _pendingTextLayouts.clear();
      return;
    }

    final stopwatch = Stopwatch()..start();
    var processed = 0;
    var recordedAnyExtent = false;
    while (_pendingTextLayouts.isNotEmpty) {
      final request = _pendingTextLayouts.removeFirst();
      final current = _messageMetricsForViewportIndex(request.index);
      if (current == null || current.message.id != request.message.id) {
        continue;
      }

      _recordTextLayoutExtent(request);
      recordedAnyExtent = true;
      processed++;
      if (processed > 0 && stopwatch.elapsed >= _textWarmupFrameBudget) {
        break;
      }
    }

    if (recordedAnyExtent) {
      _geometry.requestWindowRefresh();
      if (_refreshPreparedRangeFromLastLayout()) {
        setState(() {});
      }
    }
    _scheduleTextWarmup();
  }

  bool _refreshPreparedRangeFromLastLayout() {
    final textStyles = _lastMessageTextStyles;
    final textScaler = _lastTextScaler;
    final textDirection = _lastTextDirection;
    if (textStyles == null || textScaler == null || textDirection == null) {
      return false;
    }

    final previousFirst = _preparedFirstIndex;
    final previousLast = _preparedLastIndex;
    _updatePreparedRange(
      textScaler: textScaler,
      locale: _lastLocale,
      textDirection: textDirection,
      maxBubbleWidth: _lastMaxBubbleWidth,
      textStyles: textStyles,
    );
    return previousFirst != _preparedFirstIndex ||
        previousLast != _preparedLastIndex;
  }

  void _scheduleViewportMaintenance() {
    if (_viewportMaintenanceScheduled) {
      return;
    }

    _viewportMaintenanceScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _viewportMaintenanceScheduled = false;
      if (!mounted) {
        return;
      }
      _runViewportMaintenance();
    });
  }

  void _runViewportMaintenance() {
    final textStyles = _lastMessageTextStyles;
    final textScaler = _lastTextScaler;
    final textDirection = _lastTextDirection;
    if (textStyles == null || textScaler == null || textDirection == null) {
      return;
    }

    final firstRangeUpdate = _refreshVisibleRange(notify: false);
    _updatePreparedTextLayouts(
      maxBubbleWidth: _lastMaxBubbleWidth,
      textStyles: textStyles,
      textScaler: textScaler,
      locale: _lastLocale,
      textDirection: textDirection,
    );
    final measuredRangeUpdate = _refreshVisibleRange(notify: false);
    if (measuredRangeUpdate.visibleRangeChanged) {
      _updatePreparedTextLayouts(
        maxBubbleWidth: _lastMaxBubbleWidth,
        textStyles: textStyles,
        textScaler: textScaler,
        locale: _lastLocale,
        textDirection: textDirection,
      );
    }

    _seedPreparedViewportIfNeeded(
      maxBubbleWidth: _lastMaxBubbleWidth,
      textStyles: textStyles,
      textScaler: textScaler,
      locale: _lastLocale,
      textDirection: textDirection,
    );
    final preparedRangeChanged = _refreshPreparedRangeFromLastLayout();
    if (firstRangeUpdate.materializedRangeChanged ||
        measuredRangeUpdate.materializedRangeChanged ||
        preparedRangeChanged) {
      setState(() {});
    }
  }

  double _preparedMessageExtent({
    required _MessageParagraphLayout? bodyLayout,
    required ChatMessage message,
    required double bodyMaxWidth,
    required double bubbleMaxWidth,
    required _MessageParagraphLayout? senderLayout,
    required bool showSenderName,
    required bool showAvatar,
  }) {
    final outerTopSpacing = showSenderName ? 12.0 : 2.0;
    final bodyHeight = bodyLayout?.height ?? 0;
    final isImageOnly = message.hasImage && message.body.isEmpty;
    final imageMaxWidth = isImageOnly ? bubbleMaxWidth : bodyMaxWidth;
    final imageSize = _HistoryExtentEstimator.imagePreviewSize(
      message,
      imageMaxWidth,
    );
    final imageHeight = imageSize.height;
    final mediaTextGap = imageHeight > 0 && bodyHeight > 0 ? 8.0 : 0.0;
    final verticalPadding = isImageOnly
        ? 0.0
        : _HistoryExtentEstimator._bubbleVerticalPadding;
    final bubbleHeight =
        imageHeight + mediaTextGap + bodyHeight + verticalPadding;
    final senderHeight = showSenderName
        ? (senderLayout?.height ?? 0) +
              _HistoryExtentEstimator._senderBottomPadding
        : 0.0;
    final avatarHeight = showAvatar ? 30.0 : 0.0;
    final contentHeight = senderHeight + bubbleHeight;
    return outerTopSpacing +
        (contentHeight > avatarHeight ? contentHeight : avatarHeight);
  }

  bool _shouldLayoutMessageBody(ChatMessage message) {
    return message.body.isNotEmpty ||
        message.formattedBody != null ||
        !message.hasImage;
  }

  void _attachViewportOffset(ViewportOffset offset) {
    if (_viewportOffset == offset) {
      return;
    }

    _viewportOffset?.removeListener(_handleViewportOffsetChanged);
    _viewportOffset = offset;
    offset.addListener(_handleViewportOffsetChanged);
  }

  void _handleViewportOffsetChanged() {
    _refreshVisibleRange();
    _scheduleViewportMaintenance();
  }

  void _handleGeometryChanged() {
    _refreshVisibleRange();
    _scheduleViewportMaintenance();
  }

  ({
    bool scheduledBuild,
    bool visibleRangeChanged,
    bool materializedRangeChanged,
  })
  _refreshVisibleRange({double? viewportHeight, bool notify = true}) {
    if (viewportHeight != null) {
      _viewportHeight = viewportHeight;
    }

    if (_geometry.itemCount <= 0 || _viewportHeight <= 0) {
      return _setVisibleRange(0, -1, 0, -1, notify: notify);
    }

    final pixels = _effectiveScrollPixels(viewportHeight: _viewportHeight);
    final visibleStart = (pixels - _preparedCacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final visibleEnd = pixels + _viewportHeight + _preparedCacheExtent;
    final firstIndex = _geometry.indexAtOffset(visibleStart);
    final lastIndex = _geometry.indexAtOffset(visibleEnd);

    final materializedStart = (pixels - _materializedCacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final materializedEnd = pixels + _viewportHeight + _materializedCacheExtent;
    final desiredMaterializedFirstIndex = _geometry.indexAtOffset(
      materializedStart,
    );
    final desiredMaterializedLastIndex = _geometry.indexAtOffset(
      materializedEnd,
    );
    var materializedFirstIndex = desiredMaterializedFirstIndex;
    var materializedLastIndex = desiredMaterializedLastIndex;
    if (_materializedCacheExtent > 0 &&
        _materializedFirstIndex <= _materializedLastIndex &&
        _materializedFirstIndex <= desiredMaterializedFirstIndex &&
        _materializedLastIndex >= desiredMaterializedLastIndex) {
      materializedFirstIndex = _materializedFirstIndex;
      materializedLastIndex = _materializedLastIndex;
    }

    return _setVisibleRange(
      firstIndex,
      lastIndex,
      materializedFirstIndex,
      materializedLastIndex,
      notify: notify,
    );
  }

  ({
    bool scheduledBuild,
    bool visibleRangeChanged,
    bool materializedRangeChanged,
  })
  _setVisibleRange(
    int firstIndex,
    int lastIndex,
    int materializedFirstIndex,
    int materializedLastIndex, {
    required bool notify,
  }) {
    if (_visibleFirstIndex == firstIndex &&
        _visibleLastIndex == lastIndex &&
        _materializedFirstIndex == materializedFirstIndex &&
        _materializedLastIndex == materializedLastIndex) {
      return (
        scheduledBuild: false,
        visibleRangeChanged: false,
        materializedRangeChanged: false,
      );
    }

    final visibleRangeChanged =
        _visibleFirstIndex != firstIndex || _visibleLastIndex != lastIndex;
    final materializedRangeChanged =
        _materializedFirstIndex != materializedFirstIndex ||
        _materializedLastIndex != materializedLastIndex;

    void updateVisibleRange() {
      _visibleFirstIndex = firstIndex;
      _visibleLastIndex = lastIndex;
      _materializedFirstIndex = materializedFirstIndex;
      _materializedLastIndex = materializedLastIndex;
    }

    if (notify && materializedRangeChanged && mounted) {
      setState(updateVisibleRange);
      return (
        scheduledBuild: true,
        visibleRangeChanged: visibleRangeChanged,
        materializedRangeChanged: materializedRangeChanged,
      );
    } else {
      updateVisibleRange();
      return (
        scheduledBuild: false,
        visibleRangeChanged: visibleRangeChanged,
        materializedRangeChanged: materializedRangeChanged,
      );
    }
  }

  int _itemCount(bool showHistoryStatus) {
    return widget.messages.length + 3 + (showHistoryStatus ? 1 : 0);
  }

  int _historyIndex() {
    return widget.messages.length + 2;
  }

  int _topPaddingIndex(bool showHistoryStatus) {
    return _historyIndex() + (showHistoryStatus ? 1 : 0);
  }

  double _estimateExtentForIndex(int index, bool showHistoryStatus) {
    if (index == 0) {
      return _viewportPadding.bottom;
    }

    if (index == 1) {
      return _extentEstimator.typingIndicatorExtent(widget.typingUsers);
    }

    if (showHistoryStatus && index == _historyIndex()) {
      return _extentEstimator.historyPaginationExtent(
        isLoading: widget.isLoadingPreviousMessages,
      );
    }

    if (index == _topPaddingIndex(showHistoryStatus)) {
      return _viewportPadding.top;
    }

    final messageMetrics = _messageMetricsForViewportIndex(index);
    if (messageMetrics == null) {
      return 56;
    }

    if (messageMetrics.message.isSystem) {
      return _extentEstimator.systemMessageExtent(messageMetrics.message);
    }

    return _extentEstimator.messageBubbleExtent(
      message: messageMetrics.message,
      showSenderName: messageMetrics.isFirstInGroup,
      showAvatar: !messageMetrics.message.isMe && messageMetrics.isFirstInGroup,
    );
  }

  Widget _buildItem(
    int index,
    bool showHistoryStatus,
    double maxBubbleWidth,
    _MessageTextStyles messageTextStyles,
    _MessageMetrics? precomputedMessageMetrics,
  ) {
    if (index == 0) {
      return SizedBox(height: _viewportPadding.bottom);
    }

    if (index == 1) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
        child: _TypingIndicator(typingUsers: widget.typingUsers),
      );
    }

    if (showHistoryStatus && index == _historyIndex()) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
        child: _HistoryPaginationIndicator(
          isLoading: widget.isLoadingPreviousMessages,
        ),
      );
    }

    if (index == _topPaddingIndex(showHistoryStatus)) {
      return SizedBox(height: _viewportPadding.top);
    }

    final messageMetrics =
        precomputedMessageMetrics ?? _messageMetricsForViewportIndex(index);
    if (messageMetrics == null) {
      return const SizedBox.shrink();
    }

    final message = messageMetrics.message;
    return Padding(
      key: ValueKey(message.id),
      padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
      child: message.isSystem
          ? _SystemTimelineEvent(
              message: message,
              textStyle: messageTextStyles.systemStyle,
            )
          : _MessageBubble(
              roomId: widget.roomId,
              message: message,
              maxBubbleWidth: maxBubbleWidth,
              textStyles: messageTextStyles,
              showSenderName: messageMetrics.isFirstInGroup,
              showAvatar: !message.isMe && messageMetrics.isFirstInGroup,
              isFirstInGroup: messageMetrics.isFirstInGroup,
              isLastInGroup: messageMetrics.isLastInGroup,
              onOpenImage: widget.onOpenImage,
            ),
    );
  }

  _MessageMetrics? _messageMetricsForViewportIndex(int index) {
    final messageIndex = widget.messages.length - index + 1;
    if (messageIndex < 0 || messageIndex >= widget.messages.length) {
      return null;
    }

    final message = widget.messages[messageIndex];
    final previousMessage = messageIndex > 0
        ? widget.messages[messageIndex - 1]
        : null;
    final nextMessage = messageIndex < widget.messages.length - 1
        ? widget.messages[messageIndex + 1]
        : null;

    final isFirstInGroup =
        previousMessage == null ||
        previousMessage.isSystem ||
        previousMessage.senderId != message.senderId;
    final isLastInGroup =
        nextMessage == null ||
        nextMessage.isSystem ||
        nextMessage.senderId != message.senderId;

    return _MessageMetrics(
      message: message,
      isFirstInGroup: isFirstInGroup,
      isLastInGroup: isLastInGroup,
    );
  }
}

class _MessageMetrics {
  final ChatMessage message;
  final bool isFirstInGroup;
  final bool isLastInGroup;

  const _MessageMetrics({
    required this.message,
    required this.isFirstInGroup,
    required this.isLastInGroup,
  });
}

class _PendingMessageTextLayout {
  final int index;
  final ChatMessage message;
  final bool isFirstInGroup;
  final bool showAvatar;
  final TextStyle bodyStyle;
  final TextStyle senderStyle;
  final TextStyle systemStyle;
  final TextScaler textScaler;
  final Locale? locale;
  final TextDirection textDirection;
  final double bodyMaxWidth;
  final double bubbleMaxWidth;
  final double senderMaxWidth;
  final double systemMaxWidth;

  const _PendingMessageTextLayout({
    required this.index,
    required this.message,
    required this.isFirstInGroup,
    required this.showAvatar,
    required this.bodyStyle,
    required this.senderStyle,
    required this.systemStyle,
    required this.textScaler,
    required this.locale,
    required this.textDirection,
    required this.bodyMaxWidth,
    required this.bubbleMaxWidth,
    required this.senderMaxWidth,
    required this.systemMaxWidth,
  });
}

class _HistoryViewport extends MultiChildRenderObjectWidget {
  final ViewportOffset offset;
  final _HistoryGeometry geometry;
  final double cacheExtent;
  final int preparedFirstIndex;
  final int preparedLastIndex;

  const _HistoryViewport({
    required this.offset,
    required this.geometry,
    required this.cacheExtent,
    required this.preparedFirstIndex,
    required this.preparedLastIndex,
    required super.children,
  });

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderHistoryViewport(
      offset: offset,
      geometry: geometry,
      cacheExtent: cacheExtent,
      preparedFirstIndex: preparedFirstIndex,
      preparedLastIndex: preparedLastIndex,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHistoryViewport renderObject,
  ) {
    renderObject
      ..offset = offset
      ..geometryIndex = geometry
      ..cacheExtent = cacheExtent
      ..preparedRange = (preparedFirstIndex, preparedLastIndex);
  }
}

class _HistoryViewportItem
    extends ParentDataWidget<_HistoryViewportParentData> {
  final int index;

  const _HistoryViewportItem({
    super.key,
    required this.index,
    required super.child,
  });

  @override
  void applyParentData(RenderObject renderObject) {
    final parentData = renderObject.parentData! as _HistoryViewportParentData;
    if (parentData.index == index) {
      return;
    }

    parentData.index = index;
    final parent = renderObject.parent;
    if (parent is RenderObject) {
      parent.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => _HistoryViewport;
}

class _HistoryViewportParentData extends ContainerBoxParentData<RenderBox> {
  int index = 0;
}

class _RenderHistoryViewport extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _HistoryViewportParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _HistoryViewportParentData> {
  ViewportOffset _offset;
  _HistoryGeometry _geometry;
  double _cacheExtent;
  int _preparedFirstIndex;
  int _preparedLastIndex;
  double _scrollMin = 0;
  double _scrollMax = 0;
  double _preparedStartOffset = 0;
  double _preparedEndOffset = 0;
  double? _lastEffectiveScrollPixels;

  _RenderHistoryViewport({
    required ViewportOffset offset,
    required _HistoryGeometry geometry,
    required double cacheExtent,
    required int preparedFirstIndex,
    required int preparedLastIndex,
  }) : _offset = offset,
       _geometry = geometry,
       _cacheExtent = cacheExtent,
       _preparedFirstIndex = preparedFirstIndex,
       _preparedLastIndex = preparedLastIndex;

  set offset(ViewportOffset value) {
    if (_offset == value) {
      return;
    }

    _offset.removeListener(_handleOffsetChanged);
    _offset = value;
    _offset.addListener(_handleOffsetChanged);
    _lastEffectiveScrollPixels = null;
    markNeedsPaint();
  }

  set geometryIndex(_HistoryGeometry value) {
    if (_geometry == value) {
      return;
    }

    if (attached) {
      _geometry.removeListener(_handleGeometryChanged);
    }
    _geometry = value;
    if (attached) {
      _geometry.addListener(_handleGeometryChanged);
    }
    _lastEffectiveScrollPixels = null;
    markNeedsLayout();
  }

  set cacheExtent(double value) {
    if (_cacheExtent == value) {
      return;
    }

    _cacheExtent = value;
    _lastEffectiveScrollPixels = null;
    markNeedsLayout();
  }

  set preparedRange((int, int) value) {
    if (_preparedFirstIndex == value.$1 && _preparedLastIndex == value.$2) {
      return;
    }

    _preparedFirstIndex = value.$1;
    _preparedLastIndex = value.$2;
    _lastEffectiveScrollPixels = null;
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _offset.addListener(_handleOffsetChanged);
    _geometry.addListener(_handleGeometryChanged);
  }

  @override
  void detach() {
    _offset.removeListener(_handleOffsetChanged);
    _geometry.removeListener(_handleGeometryChanged);
    super.detach();
  }

  void _handleOffsetChanged() {
    final effectiveScrollPixels = _effectiveScrollPixels();
    final lastEffectiveScrollPixels = _lastEffectiveScrollPixels;
    if (lastEffectiveScrollPixels != null &&
        (lastEffectiveScrollPixels - effectiveScrollPixels).abs() <= 0.01) {
      return;
    }

    _lastEffectiveScrollPixels = effectiveScrollPixels;
    markNeedsPaint();
  }

  void _handleGeometryChanged() {
    _lastEffectiveScrollPixels = null;
    markNeedsLayout();
  }

  @override
  bool get sizedByParent => true;

  @override
  bool get isRepaintBoundary => true;

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! _HistoryViewportParentData) {
      child.parentData = _HistoryViewportParentData();
    }
  }

  @override
  void performResize() {
    size = constraints.biggest;
    if (!size.isFinite) {
      size = constraints.constrain(const Size(0, 0));
    }
  }

  @override
  void performLayout() {
    _offset.applyViewportDimension(size.height);

    final childConstraints = BoxConstraints(
      minWidth: size.width,
      maxWidth: size.width,
      minHeight: 0,
      maxHeight: double.infinity,
    );

    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      child.layout(childConstraints, parentUsesSize: true);
      _geometry.recordMeasuredExtent(
        parentData.index,
        child.size.height,
        notify: false,
      );
      final itemEndOffset = _geometry.offsetOf(parentData.index + 1);
      final childOffset = Offset(0, size.height - itemEndOffset);
      if (parentData.offset != childOffset) {
        parentData.offset = childOffset;
      }
      child = parentData.nextSibling;
    }

    _updateScrollBounds();
    _offset.applyContentDimensions(_scrollMin, _scrollMax);
    _lastEffectiveScrollPixels = _effectiveScrollPixels();
    _requestWindowRefreshIfNeeded();
  }

  void _updateScrollBounds() {
    final estimatedTotalExtent = _geometry.estimatedTotalExtent;
    final fullMax = (estimatedTotalExtent - size.height).clamp(
      0.0,
      double.infinity,
    );
    if (_preparedFirstIndex > _preparedLastIndex ||
        _preparedFirstIndex < 0 ||
        _preparedLastIndex >= _geometry.itemCount) {
      _preparedStartOffset = 0;
      _preparedEndOffset = estimatedTotalExtent;
    } else {
      _preparedStartOffset = _geometry.offsetOf(_preparedFirstIndex);
      _preparedEndOffset = _geometry.offsetOf(_preparedLastIndex + 1);
    }

    _scrollMin = 0;
    _scrollMax = fullMax.toDouble();
  }

  void _requestWindowRefreshIfNeeded() {
    final first = firstChild;
    final last = lastChild;
    if (first == null || last == null) {
      return;
    }
    if (_preparedFirstIndex > _preparedLastIndex) {
      return;
    }

    final firstParentData = first.parentData! as _HistoryViewportParentData;
    final lastParentData = last.parentData! as _HistoryViewportParentData;
    final scrollPixels = _effectiveScrollPixels();
    final rawDesiredStart = (scrollPixels - _cacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final rawDesiredEnd = scrollPixels + size.height + _cacheExtent;
    final desiredStart = rawDesiredStart < _preparedStartOffset
        ? _preparedStartOffset
        : rawDesiredStart;
    final desiredEnd = rawDesiredEnd > _preparedEndOffset
        ? _preparedEndOffset
        : rawDesiredEnd;
    final mountedStart = _geometry.offsetOf(firstParentData.index);
    final mountedEnd = _geometry.offsetOf(lastParentData.index + 1);
    const tolerance = 24.0;

    if (mountedStart > desiredStart + tolerance ||
        mountedEnd < desiredEnd - tolerance) {
      _geometry.requestWindowRefresh();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      (context, offset) => _paintVisibleChildren(context, offset),
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(
      result,
      position: Offset(position.dx, position.dy - _effectiveScrollPixels()),
    );
  }

  void _paintVisibleChildren(PaintingContext context, Offset offset) {
    final scrollTranslation = Offset(0, _effectiveScrollPixels());
    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      context.paintChild(child, offset + parentData.offset + scrollTranslation);
      child = parentData.nextSibling;
    }
  }

  double _effectiveScrollPixels() {
    return _offset.pixels.clamp(_scrollMin, _scrollMax).toDouble();
  }
}

class _HistoryGeometry extends ChangeNotifier {
  int _itemCount = 0;
  int? _resetToken;
  double Function(int index) _estimateExtent = (_) => 56;
  final List<double> _prefixExtents = [0];
  final List<double?> _measuredExtents = [];
  bool _hasQueuedNotification = false;
  bool _isDisposed = false;

  int get itemCount => _itemCount;

  double extentOfRange(int startIndex, int endIndex) {
    if (startIndex < 0 || startIndex >= _itemCount || endIndex < startIndex) {
      return 0;
    }

    final clampedEndIndex = endIndex < _itemCount ? endIndex : _itemCount - 1;
    return offsetOf(clampedEndIndex + 1) - offsetOf(startIndex);
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }

  void configure({
    required int itemCount,
    required int resetToken,
    required double Function(int index) estimateExtent,
  }) {
    _estimateExtent = estimateExtent;
    if (_resetToken != resetToken) {
      _resetToken = resetToken;
      _itemCount = itemCount;
      _measuredExtents
        ..clear()
        ..length = itemCount;
      _clearPrefixExtents();
      _scheduleNotification();
      return;
    }

    _itemCount = itemCount;
    if (_measuredExtents.length < itemCount) {
      _measuredExtents.length = itemCount;
    } else if (_measuredExtents.length > itemCount) {
      _measuredExtents.removeRange(itemCount, _measuredExtents.length);
      if (_prefixExtents.length > itemCount + 1) {
        _prefixExtents.removeRange(itemCount + 1, _prefixExtents.length);
      }
    }
  }

  void _clearPrefixExtents() {
    _prefixExtents
      ..clear()
      ..add(0);
  }

  double get estimatedTotalExtent {
    _ensurePrefixThrough(_itemCount);
    return _prefixExtents.last;
  }

  double offsetOf(int index) {
    final clampedIndex = index.clamp(0, _itemCount);
    _ensurePrefixThrough(clampedIndex);
    return _prefixExtents[clampedIndex];
  }

  void recordMeasuredExtent(int index, double extent, {bool notify = true}) {
    if (index < 0 || index >= _itemCount || extent <= 0) {
      return;
    }

    _ensurePrefixThrough(index);
    _ensurePrefixThrough(index + 1);
    final previousExtent = _measuredExtents[index];
    if (previousExtent != null && (previousExtent - extent).abs() <= 0.5) {
      return;
    }

    final oldExtent = _extentFor(index);
    _measuredExtents[index] = extent;
    final delta = extent - oldExtent;
    if (delta.abs() > 0.5 && index + 1 < _prefixExtents.length) {
      for (var i = index + 1; i < _prefixExtents.length; i++) {
        _prefixExtents[i] += delta;
      }
    }
    if (notify) {
      _scheduleNotification();
    }
  }

  void requestWindowRefresh() {
    _scheduleNotification();
  }

  int indexAtOffset(double scrollOffset) {
    if (_itemCount <= 0) {
      return 0;
    }

    final targetOffset = scrollOffset.clamp(0, double.infinity).toDouble();
    _ensurePrefixPast(targetOffset);
    var low = 0;
    var high = _prefixExtents.length - 1;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (_prefixExtents[mid] <= targetOffset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }

    return (low - 1).clamp(0, _itemCount - 1);
  }

  void _ensurePrefixPast(double scrollOffset) {
    while (_prefixExtents.length <= _itemCount &&
        _prefixExtents.last <= scrollOffset) {
      _appendNextExtent();
    }
  }

  void _ensurePrefixThrough(int exclusiveIndex) {
    final targetIndex = exclusiveIndex.clamp(0, _itemCount);
    while (_prefixExtents.length <= targetIndex) {
      _appendNextExtent();
    }
  }

  void _appendNextExtent() {
    final index = _prefixExtents.length - 1;
    if (index >= _itemCount) {
      return;
    }

    _prefixExtents.add(_prefixExtents.last + _extentFor(index));
  }

  double _extentFor(int index) {
    return _measuredExtents[index] ?? _estimateExtent(index);
  }

  void _scheduleNotification() {
    if (_isDisposed || _hasQueuedNotification) {
      return;
    }

    _hasQueuedNotification = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _hasQueuedNotification = false;
      if (_isDisposed) {
        return;
      }
      notifyListeners();
    });
  }
}

class _HistoryExtentEstimator {
  static const double _systemHorizontalPadding = 56;
  static const double _bubbleHorizontalPadding = 28;
  static const double _bubbleVerticalPadding = 20;
  static const double _senderBottomPadding = 4;
  static const double _senderMeRightPadding = 12;
  static const double _typingTopMargin = 10;
  static const double _typingMinHeight = 36;
  static const double _historyVerticalPadding = 32;
  static const double _historySpinnerExtent = 20;

  late TextScaler _textScaler;
  late TextStyle _bodyStyle;
  late TextStyle _incomingBodyStyle;
  late TextStyle _senderStyle;
  late TextStyle _systemStyle;
  late TextStyle _typingStyle;
  late TextStyle _historyStyle;
  double contentWidth = 0;
  double maxBubbleWidth = 0;
  int layoutFingerprint = 0;

  void updateContext({
    required BuildContext context,
    required double contentWidth,
    required double maxBubbleWidth,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final textScaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.localeOf(context);
    final textDirection = Directionality.of(context);
    final bodyBaseStyle = textTheme.bodyMedium ?? const TextStyle();
    final senderBaseStyle = textTheme.labelMedium ?? const TextStyle();
    final smallBaseStyle = textTheme.bodySmall ?? const TextStyle();

    this.contentWidth = contentWidth;
    this.maxBubbleWidth = maxBubbleWidth;
    _textScaler = textScaler;
    _bodyStyle = bodyBaseStyle.copyWith(
      color: colorScheme.onPrimary,
      height: 1.3,
    );
    _incomingBodyStyle = bodyBaseStyle.copyWith(
      color: colorScheme.onSurface,
      height: 1.3,
    );
    _senderStyle = senderBaseStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w600,
    );
    _systemStyle = smallBaseStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w500,
      height: 1.35,
      fontStyle: FontStyle.normal,
    );
    _typingStyle = smallBaseStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w500,
    );
    _historyStyle = smallBaseStyle.copyWith(
      color: colorScheme.onSurfaceVariant,
      fontWeight: FontWeight.w500,
    );

    layoutFingerprint = Object.hash(
      contentWidth,
      maxBubbleWidth,
      textDirection,
      textScaler.scale(1),
      locale,
      _styleFingerprint(_bodyStyle),
      _styleFingerprint(_incomingBodyStyle),
      _styleFingerprint(_senderStyle),
      _styleFingerprint(_systemStyle),
      _styleFingerprint(_typingStyle),
      _styleFingerprint(_historyStyle),
    );
  }

  double typingIndicatorExtent(List<String> typingUsers) {
    final text = _buildTypingText(typingUsers);
    final contentHeight = text == null
        ? 0.0
        : _estimateTextHeight(text, _typingStyle, maxWidth: contentWidth);
    return _typingTopMargin +
        (_typingMinHeight > contentHeight + 16
            ? _typingMinHeight
            : contentHeight + 16);
  }

  double historyPaginationExtent({required bool isLoading}) {
    if (isLoading) {
      return _historyVerticalPadding + _historySpinnerExtent;
    }

    return _historyVerticalPadding +
        _estimateTextHeight(
          'Beginning of room',
          _historyStyle,
          maxWidth: contentWidth,
        );
  }

  double systemMessageExtent(ChatMessage message) {
    final textHeight = _estimateTextHeight(
      _messageTextForEstimate(message),
      _systemStyle,
      maxWidth: contentWidth - _systemHorizontalPadding,
    );
    return textHeight + 20;
  }

  double messageBubbleExtent({
    required ChatMessage message,
    required bool showSenderName,
    required bool showAvatar,
  }) {
    final outerTopSpacing = showSenderName ? 12.0 : 2.0;
    final bodyStyle = _messageBodyStyleForMessage(
      message,
      message.isMe ? _bodyStyle : _incomingBodyStyle,
    );
    final bodyMaxWidth = maxBubbleWidth - _bubbleHorizontalPadding;
    final isImageOnly = message.hasImage && message.body.isEmpty;
    final imageMaxWidth = isImageOnly ? maxBubbleWidth : bodyMaxWidth;
    final imageSize = imagePreviewSize(message, imageMaxWidth);
    final imageHeight = imageSize.height;
    final textHeight = message.body.isEmpty && message.hasImage
        ? 0.0
        : _estimateTextHeight(
            _messageTextForEstimate(message),
            bodyStyle,
            maxWidth: bodyMaxWidth,
          );
    final mediaTextGap = imageHeight > 0 && textHeight > 0 ? 8.0 : 0.0;
    final verticalPadding = isImageOnly ? 0.0 : _bubbleVerticalPadding;
    final bubbleHeight =
        imageHeight + mediaTextGap + textHeight + verticalPadding;
    final senderHeight = showSenderName
        ? _estimateTextHeight(
                message.senderName,
                _senderStyle,
                maxWidth: message.isMe
                    ? maxBubbleWidth - _senderMeRightPadding
                    : maxBubbleWidth,
              ) +
              _senderBottomPadding
        : 0.0;
    final avatarHeight = showAvatar ? 30.0 : 0.0;
    final contentHeight = senderHeight + bubbleHeight;
    return outerTopSpacing +
        (contentHeight > avatarHeight ? contentHeight : avatarHeight);
  }

  static Size imagePreviewSize(ChatMessage message, double maxWidth) {
    if (!message.hasImage || maxWidth <= 0) {
      return Size.zero;
    }

    final width = message.imageWidth;
    final height = message.imageHeight;
    final maxHeight = maxWidth * 1.25;
    final upperBound = maxHeight < 260.0 ? maxHeight : 260.0;

    if (width == null || height == null || width <= 0 || height <= 0) {
      return Size(maxWidth, upperBound < 180.0 ? upperBound : 180.0);
    }

    final naturalWidth = width.toDouble();
    final naturalHeight = height.toDouble();
    final scale = <double>[
      1,
      maxWidth / naturalWidth,
      upperBound / naturalHeight,
    ].reduce((current, next) => next < current ? next : current);

    return Size(naturalWidth * scale, naturalHeight * scale);
  }

  String _messageTextForEstimate(ChatMessage message) {
    final formattedBody = message.formattedBody;
    if (formattedBody == null) {
      return _PlainTextQuoteParser(message.body).parse().text;
    }
    final markup = _MessageMarkupCache.instance.obtain(formattedBody);
    if (markup.quoteRanges.isEmpty &&
        markup.runs.isEmpty &&
        markup.linkRanges.isEmpty) {
      return _PlainTextQuoteParser(markup.text).parse().text;
    }
    return markup.text;
  }

  double _estimateTextHeight(
    String text,
    TextStyle style, {
    required double maxWidth,
    int? maxLines,
  }) {
    final fontSize = _textScaler.scale(style.fontSize ?? 14);
    final heightMultiplier = style.height ?? 1.2;
    final lineHeight = fontSize * heightMultiplier;
    final usableWidth = maxWidth.clamp(fontSize, double.infinity).toDouble();
    final unitsPerLine = (usableWidth / (fontSize * 0.56))
        .clamp(1, double.infinity)
        .toDouble();
    final estimatedLines = _estimateLineCount(text, unitsPerLine);
    final clampedLines = maxLines == null
        ? estimatedLines
        : estimatedLines.clamp(1, maxLines);
    return clampedLines * lineHeight;
  }

  int _estimateLineCount(String text, double unitsPerLine) {
    if (text.isEmpty) {
      return 1;
    }

    var lineCount = 0;
    for (final paragraph in text.split('\n')) {
      final units = _estimateTextUnits(paragraph);
      lineCount += (units / unitsPerLine).ceil().clamp(1, 1 << 20);
    }
    return lineCount;
  }

  double _estimateTextUnits(String text) {
    var units = 0.0;
    var unbrokenRunLength = 0;
    for (final rune in text.runes) {
      if (_isBreakRune(rune)) {
        unbrokenRunLength = 0;
      } else {
        unbrokenRunLength++;
      }

      if (_isWideRune(rune)) {
        units += 1.8;
      } else if (rune > 0xffff) {
        units += 1.4;
      } else if (unbrokenRunLength > 24) {
        units += 1.35;
      } else {
        units += 1.0;
      }
    }
    return units;
  }

  bool _isBreakRune(int rune) {
    return rune == 0x20 ||
        rune == 0x09 ||
        rune == 0x2f ||
        rune == 0x2d ||
        rune == 0x5f ||
        rune == 0x2e ||
        rune == 0x2c ||
        rune == 0x3a ||
        rune == 0x3b;
  }

  bool _isWideRune(int rune) {
    return (rune >= 0x1100 && rune <= 0x11ff) ||
        (rune >= 0x2e80 && rune <= 0xa4cf) ||
        (rune >= 0xac00 && rune <= 0xd7af) ||
        (rune >= 0xf900 && rune <= 0xfaff) ||
        (rune >= 0xff00 && rune <= 0xffef);
  }

  int _styleFingerprint(TextStyle style) {
    return Object.hashAll([
      style.fontFamily,
      style.fontFamilyFallback == null
          ? null
          : Object.hashAll(style.fontFamilyFallback!),
      style.fontSize,
      style.fontWeight,
      style.fontStyle,
      style.letterSpacing,
      style.wordSpacing,
      style.height,
      style.locale,
    ]);
  }

  String? _buildTypingText(List<String> typingUsers) {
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
  final TextStyle textStyle;

  const _SystemTimelineEvent({required this.message, required this.textStyle});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 10),
      child: Center(
        child: _CachedMessageText(
          cacheId: 'system-${message.id}',
          text: message.body,
          style: textStyle,
          textAlign: TextAlign.center,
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

class _MessageTextStyles {
  final TextStyle outgoingBodyStyle;
  final TextStyle incomingBodyStyle;
  final TextStyle senderStyle;
  final TextStyle systemStyle;

  const _MessageTextStyles({
    required this.outgoingBodyStyle,
    required this.incomingBodyStyle,
    required this.senderStyle,
    required this.systemStyle,
  });

  factory _MessageTextStyles.fromContext(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final bodyBaseStyle = textTheme.bodyMedium ?? const TextStyle();
    final senderBaseStyle = textTheme.labelMedium ?? const TextStyle();

    return _MessageTextStyles(
      outgoingBodyStyle: bodyBaseStyle.copyWith(
        color: colorScheme.onPrimary,
        height: 1.3,
      ),
      incomingBodyStyle: bodyBaseStyle.copyWith(
        color: colorScheme.onSurface,
        height: 1.3,
      ),
      senderStyle: senderBaseStyle.copyWith(
        color: colorScheme.onSurfaceVariant,
        fontWeight: FontWeight.w600,
      ),
      systemStyle: (textTheme.bodySmall ?? const TextStyle()).copyWith(
        color: colorScheme.onSurfaceVariant,
        fontWeight: FontWeight.w500,
        height: 1.35,
        fontStyle: FontStyle.normal,
      ),
    );
  }
}

TextStyle _messageBodyStyleForMessage(
  ChatMessage message,
  TextStyle baseStyle,
) {
  if (!_shouldUseLargeEmojiMessageStyle(message)) {
    return baseStyle;
  }

  final fontSize = baseStyle.fontSize ?? 14;
  return baseStyle.copyWith(fontSize: fontSize * 2.8, height: 1.1);
}

bool _shouldUseLargeEmojiMessageStyle(ChatMessage message) {
  return !message.isSystem &&
      !message.hasImage &&
      _isShortSingleLineEmojiText(message.body);
}

bool _isShortSingleLineEmojiText(String text) {
  if (text.isEmpty || text.contains('\n') || text.contains('\r')) {
    return false;
  }

  final runes = text.runes.toList(growable: false);
  var index = 0;
  var emojiCount = 0;
  while (index < runes.length) {
    final nextIndex = _consumeEmojiCluster(runes, index);
    if (nextIndex == index) {
      return false;
    }

    emojiCount++;
    if (emojiCount > 3) {
      return false;
    }
    index = nextIndex;
  }
  return emojiCount > 0;
}

int _consumeEmojiCluster(List<int> runes, int start) {
  var index = _consumeEmojiCore(runes, start);
  if (index == start) {
    return start;
  }

  index = _consumeEmojiTrailingCodePoints(runes, index);
  while (index < runes.length && runes[index] == 0x200d) {
    final nextIndex = _consumeEmojiCore(runes, index + 1);
    if (nextIndex == index + 1) {
      return start;
    }
    index = _consumeEmojiTrailingCodePoints(runes, nextIndex);
  }
  return index;
}

int _consumeEmojiCore(List<int> runes, int start) {
  if (start >= runes.length) {
    return start;
  }

  final rune = runes[start];
  final keycapEnd = _consumeKeycapEmoji(runes, start);
  if (keycapEnd != start) {
    return keycapEnd;
  }

  if (_isRegionalIndicator(rune)) {
    final nextIndex = start + 1;
    if (nextIndex < runes.length && _isRegionalIndicator(runes[nextIndex])) {
      return nextIndex + 1;
    }
    return start;
  }

  if (!_isEmojiBaseRune(rune)) {
    return start;
  }
  return start + 1;
}

int _consumeKeycapEmoji(List<int> runes, int start) {
  final rune = runes[start];
  if (!_isKeycapBaseRune(rune)) {
    return start;
  }

  var index = start + 1;
  if (index < runes.length && _isVariationSelector(runes[index])) {
    index++;
  }
  if (index < runes.length && runes[index] == 0x20e3) {
    return index + 1;
  }
  return start;
}

int _consumeEmojiTrailingCodePoints(List<int> runes, int start) {
  var index = start;
  while (index < runes.length && _isVariationSelector(runes[index])) {
    index++;
  }
  if (index < runes.length && _isEmojiModifier(runes[index])) {
    index++;
  }
  if (index < runes.length && _isEmojiTagRune(runes[index])) {
    while (index < runes.length && _isEmojiTagRune(runes[index])) {
      index++;
    }
  }
  return index;
}

bool _isKeycapBaseRune(int rune) {
  return rune == 0x23 || rune == 0x2a || (rune >= 0x30 && rune <= 0x39);
}

bool _isRegionalIndicator(int rune) {
  return rune >= 0x1f1e6 && rune <= 0x1f1ff;
}

bool _isVariationSelector(int rune) {
  return rune == 0xfe0e || rune == 0xfe0f;
}

bool _isEmojiModifier(int rune) {
  return rune >= 0x1f3fb && rune <= 0x1f3ff;
}

bool _isEmojiTagRune(int rune) {
  return rune >= 0xe0020 && rune <= 0xe007f;
}

bool _isEmojiBaseRune(int rune) {
  return rune == 0x00a9 ||
      rune == 0x00ae ||
      rune == 0x203c ||
      rune == 0x2049 ||
      rune == 0x2122 ||
      rune == 0x2139 ||
      (rune >= 0x2194 && rune <= 0x2199) ||
      (rune >= 0x21a9 && rune <= 0x21aa) ||
      (rune >= 0x231a && rune <= 0x231b) ||
      rune == 0x2328 ||
      rune == 0x23cf ||
      (rune >= 0x23e9 && rune <= 0x23f3) ||
      (rune >= 0x23f8 && rune <= 0x23fa) ||
      rune == 0x24c2 ||
      (rune >= 0x25aa && rune <= 0x25ab) ||
      rune == 0x25b6 ||
      rune == 0x25c0 ||
      (rune >= 0x25fb && rune <= 0x25fe) ||
      (rune >= 0x2600 && rune <= 0x27bf) ||
      (rune >= 0x2934 && rune <= 0x2935) ||
      (rune >= 0x2b05 && rune <= 0x2b07) ||
      (rune >= 0x2b1b && rune <= 0x2b1c) ||
      rune == 0x2b50 ||
      rune == 0x2b55 ||
      rune == 0x3030 ||
      rune == 0x303d ||
      rune == 0x3297 ||
      rune == 0x3299 ||
      (rune >= 0x1f000 && rune <= 0x1faff);
}

class _MessageBubble extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final double maxBubbleWidth;
  final _MessageTextStyles textStyles;
  final bool showSenderName;
  final bool showAvatar;
  final bool isFirstInGroup;
  final bool isLastInGroup;
  final ValueChanged<ChatMessage> onOpenImage;

  const _MessageBubble({
    required this.roomId,
    required this.message,
    required this.maxBubbleWidth,
    required this.textStyles,
    required this.showSenderName,
    required this.showAvatar,
    required this.isFirstInGroup,
    required this.isLastInGroup,
    required this.onOpenImage,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMe = message.isMe;

    final bubbleColor = isMe
        ? colorScheme.primary
        : colorScheme.surfaceContainerHigh;
    final bodyStyle = _messageBodyStyleForMessage(
      message,
      isMe ? textStyles.outgoingBodyStyle : textStyles.incomingBodyStyle,
    );
    final bodyMaxWidth = (maxBubbleWidth - 28)
        .clamp(0, double.infinity)
        .toDouble();
    final isImageOnly = message.hasImage && message.body.isEmpty;
    final imageMaxWidth = isImageOnly ? maxBubbleWidth : bodyMaxWidth;
    final imageSize = _HistoryExtentEstimator.imagePreviewSize(
      message,
      imageMaxWidth,
    );
    final bubblePadding = isImageOnly
        ? EdgeInsets.zero
        : const EdgeInsets.symmetric(horizontal: 14, vertical: 10);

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
                    child: _CachedMessageText(
                      cacheId: 'sender-${message.id}',
                      text: message.senderName,
                      style: textStyles.senderStyle,
                    ),
                  ),
                if (showSenderName && isMe)
                  Padding(
                    padding: const EdgeInsets.only(right: 12, bottom: 4),
                    child: _CachedMessageText(
                      cacheId: 'sender-${message.id}',
                      text: message.senderName,
                      style: textStyles.senderStyle,
                    ),
                  ),
                GestureDetector(
                  onLongPressStart: (details) =>
                      _showContextMenu(context, details.globalPosition),
                  onSecondaryTapDown: (details) =>
                      _showContextMenu(context, details.globalPosition),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxBubbleWidth),
                    child: Container(
                      padding: bubblePadding,
                      decoration: BoxDecoration(
                        color: bubbleColor,
                        borderRadius: _bubbleRadius(),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: message.hasImage
                          ? _ImageMessageContent(
                              roomId: roomId,
                              message: message,
                              imageSize: imageSize,
                              imageBorderRadius: isImageOnly
                                  ? BorderRadius.zero
                                  : const BorderRadius.all(Radius.circular(8)),
                              bodyStyle: bodyStyle,
                              onOpenImage: onOpenImage,
                            )
                          : _CachedMessageText(
                              cacheId: message.id,
                              text: message.body,
                              formattedText: message.formattedBody,
                              style: bodyStyle,
                            ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showContextMenu(BuildContext context, Offset position) async {
    final colorScheme = Theme.of(context).colorScheme;
    final action = await showMenu<_MessageContextAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        const PopupMenuItem(
          value: _MessageContextAction.copy,
          child: ListTile(
            leading: Icon(Icons.copy_outlined),
            title: Text('Copy message'),
          ),
        ),
        if (message.canDelete && message.eventId != null)
          PopupMenuItem(
            value: _MessageContextAction.delete,
            child: ListTile(
              leading: Icon(Icons.delete_outline, color: colorScheme.error),
              title: Text(
                'Delete message',
                style: TextStyle(color: colorScheme.error),
              ),
            ),
          ),
      ],
    );
    if (!context.mounted || action == null) {
      return;
    }

    switch (action) {
      case _MessageContextAction.copy:
        await Clipboard.setData(ClipboardData(text: message.body));
      case _MessageContextAction.delete:
        final eventId = message.eventId;
        if (eventId == null) {
          return;
        }
        DeleteChatMessage(roomId: roomId, eventId: eventId).sendSignalToRust();
    }
  }

  BorderRadius _bubbleRadius() {
    const radius = Radius.circular(12);
    return const BorderRadius.all(radius);
  }
}

class _ImageMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final Size imageSize;
  final BorderRadius imageBorderRadius;
  final TextStyle bodyStyle;
  final ValueChanged<ChatMessage> onOpenImage;

  const _ImageMessageContent({
    required this.roomId,
    required this.message,
    required this.imageSize,
    required this.imageBorderRadius,
    required this.bodyStyle,
    required this.onOpenImage,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _MessageImagePreview(
          roomId: roomId,
          imageSource: message.imageSource!,
          imageThumbnailSource: message.imageThumbnailSource,
          width: imageSize.width,
          height: imageSize.height,
          borderRadius: imageBorderRadius,
          onTap: () => onOpenImage(message),
        ),
        if (message.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          _CachedMessageText(
            cacheId: message.id,
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
          ),
        ],
      ],
    );
  }
}

class _MessageImagePreview extends StatefulWidget {
  final String roomId;
  final String imageSource;
  final String? imageThumbnailSource;
  final double width;
  final double height;
  final BorderRadius borderRadius;
  final VoidCallback? onTap;

  const _MessageImagePreview({
    required this.roomId,
    required this.imageSource,
    required this.imageThumbnailSource,
    required this.width,
    required this.height,
    required this.borderRadius,
    this.onTap,
  });

  @override
  State<_MessageImagePreview> createState() => _MessageImagePreviewState();
}

class _MessageImagePreviewState extends State<_MessageImagePreview> {
  static final _MessageImageRepository _repository =
      _MessageImageRepository.instance;

  _MessageImageSubscription? _subscription;
  Timer? _retryTimer;
  String? _activeKey;
  Uint8List? _bytes;
  bool _isUnavailable = false;

  @override
  void initState() {
    super.initState();
    _syncImageRequest();
  }

  @override
  void didUpdateWidget(covariant _MessageImagePreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.imageSource != widget.imageSource ||
        oldWidget.imageThumbnailSource != widget.imageThumbnailSource ||
        oldWidget.width != widget.width ||
        oldWidget.height != widget.height) {
      _syncImageRequest();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _subscription?.cancel();
    super.dispose();
  }

  void _syncImageRequest() {
    final key = _repository.buildKey(widget.roomId, widget.imageSource);
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleImageChanged);
    }

    _bytes = _repository.cachedBytesFor(key);
    _isUnavailable = _repository.isUnavailable(key);
    if (_bytes == null) {
      _repository.request(
        roomId: widget.roomId,
        imageSource: widget.imageSource,
        imageThumbnailSource: widget.imageThumbnailSource,
        width: widget.width.ceil(),
        height: widget.height.ceil(),
      );
    }
    if (_bytes == null) {
      _scheduleRetry();
    } else {
      _retryTimer?.cancel();
    }
  }

  void _scheduleRetry() {
    if (_retryTimer?.isActive ?? false) {
      return;
    }

    _retryTimer = Timer(_MessageImageRepository.retryDelay, () {
      if (mounted) {
        setState(_syncImageRequest);
      }
    });
  }

  void _handleImageChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncImageRequest);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final bytes = _bytes;

    return GestureDetector(
      onTap: widget.onTap,
      behavior: HitTestBehavior.opaque,
      child: ClipRRect(
        borderRadius: widget.borderRadius,
        child: SizedBox(
          width: widget.width,
          height: widget.height,
          child: ColoredBox(
            color: colorScheme.surfaceContainerHighest,
            child: bytes == null
                ? Icon(
                    _isUnavailable
                        ? Icons.broken_image_outlined
                        : Icons.image_outlined,
                    color: colorScheme.onSurfaceVariant,
                  )
                : Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    errorBuilder: (context, error, stackTrace) => Icon(
                      Icons.broken_image_outlined,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

enum _GalleryEdgeDirection { previous, next }

class _GalleryImageItem {
  final String messageId;
  final String imageSource;
  final String? imageThumbnailSource;
  final int? imageWidth;
  final int? imageHeight;
  final DateTime timestamp;

  const _GalleryImageItem({
    required this.messageId,
    required this.imageSource,
    required this.imageThumbnailSource,
    required this.imageWidth,
    required this.imageHeight,
    required this.timestamp,
  });

  factory _GalleryImageItem.fromMessage(ChatMessage message) {
    return _GalleryImageItem(
      messageId: message.id,
      imageSource: message.imageSource!,
      imageThumbnailSource: message.imageThumbnailSource,
      imageWidth: message.imageWidth,
      imageHeight: message.imageHeight,
      timestamp: message.timestamp,
    );
  }

  factory _GalleryImageItem.fromData(RoomMediaItemData data) {
    return _GalleryImageItem(
      messageId: data.messageId,
      imageSource: data.imageSource,
      imageThumbnailSource: data.imageThumbnailSource,
      imageWidth: data.imageWidth,
      imageHeight: data.imageHeight,
      timestamp: DateTime.fromMillisecondsSinceEpoch(data.timestampMillis),
    );
  }
}

class _ImageGalleryPage extends StatefulWidget {
  final String roomId;
  final List<_GalleryImageItem> images;
  final int initialIndex;

  const _ImageGalleryPage({
    required this.roomId,
    required this.images,
    required this.initialIndex,
  });

  @override
  State<_ImageGalleryPage> createState() => _ImageGalleryPageState();
}

class _ImageGalleryPageState extends State<_ImageGalleryPage> {
  static const int _mediaPageSize = 40;

  late final PageController _pageController;
  late final FocusNode _focusNode;
  late final StreamSubscription _mediaPageSubscription;
  late List<_GalleryImageItem> _images;
  late int _currentIndex;
  double _activeScale = 1;
  bool _isLoadingOlder = false;
  bool _isLoadingNewer = false;
  bool _hasReachedOldest = false;
  bool _hasReachedNewest = false;
  bool _openLoadedOlderPage = false;
  bool _openLoadedNewerPage = false;

  @override
  void initState() {
    super.initState();
    _images = widget.images;
    _currentIndex = widget.initialIndex.clamp(0, _images.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    _focusNode = FocusNode();
    _mediaPageSubscription = RoomMediaPageResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || response.roomId != widget.roomId) {
        return;
      }

      _handleMediaPageResponse(response);
    });
  }

  @override
  void dispose() {
    _mediaPageSubscription.cancel();
    _pageController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) {
      return;
    }

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.of(context).maybePop();
      return;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _goToIndex(_currentIndex - 1);
      return;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _goToIndex(_currentIndex + 1);
    }
  }

  void _handlePageChanged(int index) {
    setState(() {
      _currentIndex = index;
      _activeScale = 1;
    });
  }

  void _handleScaleChanged(int pageIndex, double scale) {
    if (pageIndex != _currentIndex) {
      return;
    }

    final normalizedScale = scale <= 1.01 ? 1.0 : scale;
    final scaleChangedEnough =
        (_activeScale - normalizedScale).abs() >= 0.03 ||
        (_activeScale == 1) != (normalizedScale == 1);
    if (!scaleChangedEnough) {
      return;
    }

    setState(() {
      _activeScale = normalizedScale;
    });
  }

  bool _handleEdgeSwipe(_GalleryEdgeDirection direction) {
    final targetIndex = switch (direction) {
      _GalleryEdgeDirection.previous => _currentIndex - 1,
      _GalleryEdgeDirection.next => _currentIndex + 1,
    };
    if (targetIndex < 0) {
      _loadOlderImages(openLoadedPage: true);
      return !_hasReachedOldest;
    }
    if (targetIndex >= _images.length) {
      _loadNewerImages(openLoadedPage: true);
      return !_hasReachedNewest;
    }

    _goToIndex(targetIndex);
    return true;
  }

  void _goToIndex(int index) {
    if (index < 0 || index >= _images.length || index == _currentIndex) {
      return;
    }

    setState(() {
      _activeScale = 1;
    });
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  bool _handleGalleryOverscroll(OverscrollNotification notification) {
    if (_activeScale > 1.01 || notification.metrics.axis != Axis.horizontal) {
      return false;
    }

    if (notification.overscroll < 0 && _currentIndex == 0) {
      _loadOlderImages(openLoadedPage: true);
    } else if (notification.overscroll > 0 &&
        _currentIndex == _images.length - 1) {
      _loadNewerImages(openLoadedPage: true);
    }

    return false;
  }

  void _loadOlderImages({required bool openLoadedPage}) {
    if (_isLoadingOlder || _hasReachedOldest || _images.isEmpty) {
      return;
    }

    setState(() {
      _isLoadingOlder = true;
      _openLoadedOlderPage = openLoadedPage;
    });
    RequestRoomMediaPage(
      roomId: widget.roomId,
      anchorMessageId: _images.first.messageId,
      direction: RoomMediaPageDirection.older,
      limit: _mediaPageSize,
    ).sendSignalToRust();
  }

  void _loadNewerImages({required bool openLoadedPage}) {
    if (_isLoadingNewer || _hasReachedNewest || _images.isEmpty) {
      return;
    }

    setState(() {
      _isLoadingNewer = true;
      _openLoadedNewerPage = openLoadedPage;
    });
    RequestRoomMediaPage(
      roomId: widget.roomId,
      anchorMessageId: _images.last.messageId,
      direction: RoomMediaPageDirection.newer,
      limit: _mediaPageSize,
    ).sendSignalToRust();
  }

  void _handleMediaPageResponse(RoomMediaPageResponse response) {
    switch (response.direction) {
      case RoomMediaPageDirection.older:
        _handleOlderMediaPageResponse(response);
      case RoomMediaPageDirection.newer:
        _handleNewerMediaPageResponse(response);
    }
  }

  void _handleOlderMediaPageResponse(RoomMediaPageResponse response) {
    final newItems = response.success
        ? _deduplicateMediaItems(
            response.items.map(_GalleryImageItem.fromData),
          ).toList(growable: false)
        : const <_GalleryImageItem>[];
    final targetIndex = _openLoadedOlderPage && newItems.isNotEmpty
        ? newItems.length - 1
        : _currentIndex + newItems.length;

    setState(() {
      _isLoadingOlder = false;
      _openLoadedOlderPage = false;
      _hasReachedOldest = response.reachedBoundary;
      if (newItems.isNotEmpty) {
        _images = [...newItems, ..._images];
        _currentIndex = targetIndex;
        _activeScale = 1;
      }
    });
    if (newItems.isNotEmpty) {
      _jumpGalleryToIndex(targetIndex);
    }
  }

  void _handleNewerMediaPageResponse(RoomMediaPageResponse response) {
    final newItems = response.success
        ? _deduplicateMediaItems(
            response.items.map(_GalleryImageItem.fromData),
          ).toList(growable: false)
        : const <_GalleryImageItem>[];
    final shouldOpenLoadedPage = _openLoadedNewerPage && newItems.isNotEmpty;
    final targetIndex = shouldOpenLoadedPage ? _images.length : _currentIndex;

    setState(() {
      _isLoadingNewer = false;
      _openLoadedNewerPage = false;
      _hasReachedNewest = response.reachedBoundary;
      if (newItems.isNotEmpty) {
        _images = [..._images, ...newItems];
        if (shouldOpenLoadedPage) {
          _currentIndex = targetIndex;
          _activeScale = 1;
        }
      }
    });
    if (shouldOpenLoadedPage) {
      _jumpGalleryToIndex(targetIndex);
    }
  }

  Iterable<_GalleryImageItem> _deduplicateMediaItems(
    Iterable<_GalleryImageItem> items,
  ) {
    final existingIds = _images.map((image) => image.messageId).toSet();
    return items.where((image) => existingIds.add(image.messageId));
  }

  void _jumpGalleryToIndex(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_pageController.hasClients || !mounted) {
        return;
      }

      _pageController.jumpToPage(index);
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final viewportSize = MediaQuery.sizeOf(context);
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    final targetWidth = (viewportSize.width * devicePixelRatio).ceil();
    final targetHeight = (viewportSize.height * devicePixelRatio).ceil();
    final showDesktopControls = viewportSize.width >= 720;

    return Scaffold(
      backgroundColor: colorScheme.scrim,
      body: KeyboardListener(
        autofocus: true,
        focusNode: _focusNode,
        onKeyEvent: _handleKeyEvent,
        child: ColoredBox(
          color: colorScheme.scrim,
          child: Stack(
            children: [
              NotificationListener<OverscrollNotification>(
                onNotification: _handleGalleryOverscroll,
                child: PageView.builder(
                  controller: _pageController,
                  physics: _activeScale > 1.01
                      ? const NeverScrollableScrollPhysics()
                      : const BouncingScrollPhysics(),
                  itemCount: _images.length,
                  onPageChanged: _handlePageChanged,
                  itemBuilder: (context, index) => _GalleryImageView(
                    roomId: widget.roomId,
                    image: _images[index],
                    targetWidth: targetWidth,
                    targetHeight: targetHeight,
                    isActive: index == _currentIndex,
                    onScaleChanged: (scale) =>
                        _handleScaleChanged(index, scale),
                    onEdgeSwipe: _handleEdgeSwipe,
                  ),
                ),
              ),
              PositionedDirectional(
                top: 0,
                start: 0,
                end: 0,
                child: _GalleryToolbar(
                  currentIndex: _currentIndex,
                  imageCount: _images.length,
                  onBack: () => Navigator.of(context).maybePop(),
                ),
              ),
              if (_isLoadingOlder || _isLoadingNewer)
                const PositionedDirectional(
                  top: 0,
                  start: 0,
                  end: 0,
                  child: SafeArea(
                    bottom: false,
                    child: LinearProgressIndicator(minHeight: 2),
                  ),
                ),
              if (showDesktopControls) ...[
                _GalleryPageButton(
                  alignment: Alignment.centerLeft,
                  icon: Icons.chevron_left,
                  enabled:
                      _currentIndex > 0 ||
                      (!_hasReachedOldest && !_isLoadingOlder),
                  onPressed: _currentIndex > 0
                      ? () => _goToIndex(_currentIndex - 1)
                      : () => _loadOlderImages(openLoadedPage: true),
                ),
                _GalleryPageButton(
                  alignment: Alignment.centerRight,
                  icon: Icons.chevron_right,
                  enabled:
                      _currentIndex < _images.length - 1 ||
                      (!_hasReachedNewest && !_isLoadingNewer),
                  onPressed: _currentIndex < _images.length - 1
                      ? () => _goToIndex(_currentIndex + 1)
                      : () => _loadNewerImages(openLoadedPage: true),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _GalleryToolbar extends StatelessWidget {
  final int currentIndex;
  final int imageCount;
  final VoidCallback onBack;

  const _GalleryToolbar({
    required this.currentIndex,
    required this.imageCount,
    required this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foregroundColor = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final buttonStyle = IconButton.styleFrom(
      foregroundColor: foregroundColor,
      backgroundColor: colorScheme.scrim.withValues(alpha: 0.48),
    );

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          children: [
            IconButton(
              tooltip: 'Back',
              style: buttonStyle,
              icon: const Icon(Icons.arrow_back),
              onPressed: onBack,
            ),
            Expanded(
              child: Center(
                child: Text(
                  '${currentIndex + 1} / $imageCount',
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: foregroundColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Edit',
              style: buttonStyle,
              icon: const Icon(Icons.edit_outlined),
              onPressed: () {},
            ),
            const SizedBox(width: 4),
            IconButton(
              tooltip: 'Share',
              style: buttonStyle,
              icon: const Icon(Icons.ios_share_outlined),
              onPressed: () {},
            ),
          ],
        ),
      ),
    );
  }
}

class _GalleryPageButton extends StatelessWidget {
  final Alignment alignment;
  final IconData icon;
  final bool enabled;
  final VoidCallback onPressed;

  const _GalleryPageButton({
    required this.alignment,
    required this.icon,
    required this.enabled,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Align(
      alignment: alignment,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: IconButton.filledTonal(
            color: colorScheme.onSecondaryContainer,
            iconSize: 32,
            icon: Icon(icon),
            onPressed: enabled ? onPressed : null,
          ),
        ),
      ),
    );
  }
}

class _GalleryImageView extends StatefulWidget {
  final String roomId;
  final _GalleryImageItem image;
  final int targetWidth;
  final int targetHeight;
  final bool isActive;
  final ValueChanged<double> onScaleChanged;
  final bool Function(_GalleryEdgeDirection direction) onEdgeSwipe;

  const _GalleryImageView({
    required this.roomId,
    required this.image,
    required this.targetWidth,
    required this.targetHeight,
    required this.isActive,
    required this.onScaleChanged,
    required this.onEdgeSwipe,
  });

  @override
  State<_GalleryImageView> createState() => _GalleryImageViewState();
}

class _GalleryImageViewState extends State<_GalleryImageView> {
  static const double _maxScale = 5;
  static const double _edgeSwipeDistance = 72;
  static const double _edgeTolerance = 8;
  static final _MessageImageRepository _repository =
      _MessageImageRepository.instance;

  final TransformationController _transformationController =
      TransformationController();

  _MessageImageSubscription? _subscription;
  Timer? _retryTimer;
  String? _activeKey;
  Uint8List? _bytes;
  bool _isUnavailable = false;
  bool _edgeNavigationInProgress = false;
  double _edgeDragDistance = 0;

  @override
  void initState() {
    super.initState();
    _transformationController.addListener(_handleTransformChanged);
    _syncImageRequest();
  }

  @override
  void didUpdateWidget(covariant _GalleryImageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.image.imageSource != widget.image.imageSource ||
        oldWidget.image.imageThumbnailSource !=
            widget.image.imageThumbnailSource ||
        oldWidget.targetWidth != widget.targetWidth ||
        oldWidget.targetHeight != widget.targetHeight) {
      _syncImageRequest();
    }
    if (!oldWidget.isActive && widget.isActive) {
      _resetZoom();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _subscription?.cancel();
    _transformationController.removeListener(_handleTransformChanged);
    _transformationController.dispose();
    super.dispose();
  }

  void _syncImageRequest() {
    final key = _repository.buildKey(widget.roomId, widget.image.imageSource);
    if (_activeKey != key) {
      _subscription?.cancel();
      _activeKey = key;
      _subscription = _repository.watch(key, _handleImageChanged);
      _resetZoom();
    }

    final targetLongSide = widget.targetWidth > widget.targetHeight
        ? widget.targetWidth
        : widget.targetHeight;
    _bytes = _repository.bestAvailableBytesFor(key);
    _isUnavailable = _repository.isUnavailable(key);
    if (_repository.cachedBytesFor(key, minLongSide: targetLongSide) == null) {
      _repository.request(
        roomId: widget.roomId,
        imageSource: widget.image.imageSource,
        imageThumbnailSource: widget.image.imageThumbnailSource,
        width: widget.targetWidth,
        height: widget.targetHeight,
      );
    }
    if (_bytes == null) {
      _scheduleRetry();
    } else {
      _retryTimer?.cancel();
    }
  }

  void _scheduleRetry() {
    if (_retryTimer?.isActive ?? false) {
      return;
    }

    _retryTimer = Timer(_MessageImageRepository.retryDelay, () {
      if (mounted) {
        setState(_syncImageRequest);
      }
    });
  }

  void _handleImageChanged() {
    if (!mounted) {
      return;
    }

    setState(_syncImageRequest);
  }

  void _handleTransformChanged() {
    if (!widget.isActive) {
      return;
    }

    widget.onScaleChanged(_currentScale);
  }

  double get _currentScale {
    return _transformationController.value.getMaxScaleOnAxis();
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (!widget.isActive ||
        _edgeNavigationInProgress ||
        _currentScale <= 1.01 ||
        event.delta.dx.abs() <= event.delta.dy.abs()) {
      _edgeDragDistance = 0;
      return;
    }

    final direction = event.delta.dx > 0
        ? _GalleryEdgeDirection.previous
        : _GalleryEdgeDirection.next;
    if (!_isAtHorizontalEdge(direction)) {
      _edgeDragDistance = 0;
      return;
    }

    _edgeDragDistance += event.delta.dx;
    if (_edgeDragDistance.abs() < _edgeSwipeDistance) {
      return;
    }

    _resetZoom();
    _edgeNavigationInProgress = widget.onEdgeSwipe(direction);
    if (!_edgeNavigationInProgress) {
      _edgeDragDistance = 0;
    }
  }

  void _handleInteractionEnd(ScaleEndDetails details) {
    _edgeDragDistance = 0;
    _edgeNavigationInProgress = false;
    if (_currentScale <= 1.01) {
      _resetZoom();
    }
  }

  bool _isAtHorizontalEdge(_GalleryEdgeDirection direction) {
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) {
      return false;
    }

    final size = renderObject.size;
    final matrix = _transformationController.value;
    final transformedLeft = MatrixUtils.transformPoint(matrix, Offset.zero).dx;
    final transformedRight = MatrixUtils.transformPoint(
      matrix,
      Offset(size.width, 0),
    ).dx;

    return switch (direction) {
      _GalleryEdgeDirection.previous => transformedLeft >= -_edgeTolerance,
      _GalleryEdgeDirection.next =>
        transformedRight <= size.width + _edgeTolerance,
    };
  }

  void _resetZoom() {
    _edgeDragDistance = 0;
    _edgeNavigationInProgress = false;
    _transformationController.value = Matrix4.identity();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foregroundColor = colorScheme.brightness == Brightness.dark
        ? colorScheme.onSurface
        : colorScheme.surface;
    final bytes = _bytes;

    return Listener(
      onPointerMove: _handlePointerMove,
      onPointerUp: (_) {
        _edgeDragDistance = 0;
        _edgeNavigationInProgress = false;
      },
      onPointerCancel: (_) {
        _edgeDragDistance = 0;
        _edgeNavigationInProgress = false;
      },
      child: Center(
        child: bytes == null
            ? Icon(
                _isUnavailable
                    ? Icons.broken_image_outlined
                    : Icons.image_outlined,
                size: 48,
                color: foregroundColor,
              )
            : InteractiveViewer(
                transformationController: _transformationController,
                minScale: 1,
                maxScale: _maxScale,
                boundaryMargin: EdgeInsets.zero,
                trackpadScrollCausesScale: true,
                onInteractionEnd: _handleInteractionEnd,
                child: SizedBox.expand(
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    errorBuilder: (context, error, stackTrace) => Icon(
                      Icons.broken_image_outlined,
                      size: 48,
                      color: foregroundColor,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

typedef _MessageImageChangeListener = void Function();

class _MessageImageRepository {
  static const Duration retryDelay = Duration(seconds: 10);
  static const Duration pendingTimeout = Duration(seconds: 25);
  static final _MessageImageRepository instance = _MessageImageRepository._();

  final Map<String, Uint8List> _cache = <String, Uint8List>{};
  final Map<String, int> _cacheLongSideByKey = <String, int>{};
  final Map<String, DateTime> _pendingAtByKey = <String, DateTime>{};
  final Map<String, int> _pendingLongSideByKey = <String, int>{};
  final Map<String, DateTime> _failedAtByKey = <String, DateTime>{};
  final Map<String, Set<_MessageImageChangeListener>> _listeners =
      <String, Set<_MessageImageChangeListener>>{};

  _MessageImageRepository._() {
    MessageImageResponse.rustSignalStream.listen(_handleImageResponse);
  }

  String buildKey(String roomId, String imageSource) {
    return '$roomId|$imageSource';
  }

  Uint8List? cachedBytesFor(String key, {int? minLongSide}) {
    final bytes = _cache[key];
    if (bytes == null || minLongSide == null) {
      return bytes;
    }

    final cachedLongSide = _cacheLongSideByKey[key] ?? 0;
    return cachedLongSide >= minLongSide ? bytes : null;
  }

  Uint8List? bestAvailableBytesFor(String key) {
    return _cache[key];
  }

  bool isUnavailable(String key) {
    return _failedAtByKey.containsKey(key);
  }

  _MessageImageSubscription watch(
    String key,
    _MessageImageChangeListener listener,
  ) {
    (_listeners[key] ??= <_MessageImageChangeListener>{}).add(listener);
    return _MessageImageSubscription(() {
      final listeners = _listeners[key];
      if (listeners == null) {
        return;
      }
      listeners.remove(listener);
      if (listeners.isEmpty) {
        _listeners.remove(key);
      }
    });
  }

  void request({
    required String roomId,
    required String imageSource,
    required String? imageThumbnailSource,
    required int width,
    required int height,
  }) {
    final key = buildKey(roomId, imageSource);
    final requestedLongSide = width > height ? width : height;
    final cachedLongSide = _cacheLongSideByKey[key];
    if (cachedLongSide != null && cachedLongSide >= requestedLongSide) {
      return;
    }

    final now = DateTime.now();
    final pendingAt = _pendingAtByKey[key];
    if (pendingAt != null && now.difference(pendingAt) < pendingTimeout) {
      return;
    }
    if (pendingAt != null) {
      _pendingAtByKey.remove(key);
      _pendingLongSideByKey.remove(key);
    }

    final failedAt = _failedAtByKey[key];
    if (failedAt != null && now.difference(failedAt) < retryDelay) {
      return;
    }

    _failedAtByKey.remove(key);
    _pendingAtByKey[key] = now;
    _pendingLongSideByKey[key] = requestedLongSide;

    RequestMessageImage(
      roomId: roomId,
      imageSource: imageSource,
      imageThumbnailSource: imageThumbnailSource,
      width: width.clamp(1, 2048).toInt(),
      height: height.clamp(1, 2048).toInt(),
    ).sendSignalToRust();
  }

  void _handleImageResponse(dynamic signalPack) {
    final response = signalPack.message;
    final key = buildKey(response.roomId, response.imageSource);
    final requestedLongSide = _pendingLongSideByKey.remove(key);
    _pendingAtByKey.remove(key);

    final bytes = signalPack.binary as Uint8List;
    if (response.success && bytes.isNotEmpty) {
      _cache[key] = bytes;
      if (requestedLongSide != null) {
        _cacheLongSideByKey[key] = requestedLongSide;
      }
      _failedAtByKey.remove(key);
    } else {
      _failedAtByKey[key] = DateTime.now();
    }

    _notify(key);
  }

  void _notify(String key) {
    final listeners = _listeners[key];
    if (listeners == null || listeners.isEmpty) {
      return;
    }

    for (final listener in List<_MessageImageChangeListener>.of(listeners)) {
      listener();
    }
  }
}

class _MessageImageSubscription {
  final VoidCallback _cancel;

  _MessageImageSubscription(this._cancel);

  void cancel() {
    _cancel();
  }
}

class _CachedMessageText extends LeafRenderObjectWidget {
  final String cacheId;
  final String text;
  final String? formattedText;
  final TextStyle style;
  final TextAlign textAlign;

  const _CachedMessageText({
    required this.cacheId,
    required this.text,
    this.formattedText,
    required this.style,
    this.textAlign = TextAlign.start,
  });

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderCachedMessageText(
      cacheId: cacheId,
      text: text,
      formattedText: formattedText,
      style: style,
      textAlign: textAlign,
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      textDirection: Directionality.of(context),
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCachedMessageText renderObject,
  ) {
    renderObject
      ..cacheId = cacheId
      ..text = text
      ..formattedText = formattedText
      ..style = style
      ..textAlign = textAlign
      ..textScaler = MediaQuery.textScalerOf(context)
      ..locale = Localizations.maybeLocaleOf(context)
      ..textDirection = Directionality.of(context);
  }
}

class _RenderCachedMessageText extends RenderBox
    implements MouseTrackerAnnotation {
  String _cacheId;
  String _text;
  String? _formattedText;
  TextStyle _style;
  TextAlign _textAlign;
  TextScaler _textScaler;
  Locale? _locale;
  TextDirection _textDirection;
  _MessageParagraphLayout? _layout;
  TapGestureRecognizer? _tapRecognizer;

  _RenderCachedMessageText({
    required String cacheId,
    required String text,
    required String? formattedText,
    required TextStyle style,
    required TextAlign textAlign,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
  }) : _cacheId = cacheId,
       _text = text,
       _formattedText = formattedText,
       _style = style,
       _textAlign = textAlign,
       _textScaler = textScaler,
       _locale = locale,
       _textDirection = textDirection;

  set cacheId(String value) {
    if (_cacheId == value) {
      return;
    }
    _cacheId = value;
    _clearLayout();
    markNeedsLayout();
  }

  set text(String value) {
    if (_text == value) {
      return;
    }
    _text = value;
    _clearLayout();
    markNeedsLayout();
    markNeedsSemanticsUpdate();
  }

  set formattedText(String? value) {
    if (_formattedText == value) {
      return;
    }
    _formattedText = value;
    _clearLayout();
    markNeedsLayout();
  }

  set style(TextStyle value) {
    if (_style == value) {
      return;
    }
    _style = value;
    _clearLayout();
    markNeedsLayout();
  }

  set textAlign(TextAlign value) {
    if (_textAlign == value) {
      return;
    }
    _textAlign = value;
    _clearLayout();
    markNeedsLayout();
  }

  set textScaler(TextScaler value) {
    if (_textScaler == value) {
      return;
    }
    _textScaler = value;
    _clearLayout();
    markNeedsLayout();
  }

  set locale(Locale? value) {
    if (_locale == value) {
      return;
    }
    _locale = value;
    _clearLayout();
    markNeedsLayout();
  }

  set textDirection(TextDirection value) {
    if (_textDirection == value) {
      return;
    }
    _textDirection = value;
    _clearLayout();
    markNeedsLayout();
    markNeedsSemanticsUpdate();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    if (_layout == null) {
      markNeedsLayout();
    }
  }

  @override
  void detach() {
    _clearLayout();
    super.detach();
  }

  @override
  void dispose() {
    _tapRecognizer?.dispose();
    _tapRecognizer = null;
    super.dispose();
  }

  @override
  void performLayout() {
    final layoutWidth = constraints.maxWidth.isFinite
        ? constraints.maxWidth
        : constraints.biggest.width;
    final constrainedWidth = layoutWidth.isFinite
        ? layoutWidth.clamp(0.0, double.infinity).toDouble()
        : 0.0;
    final layout = _MessageParagraphCache.instance.obtain(
      cacheId: _cacheId,
      text: _text,
      formattedText: _formattedText,
      style: _style,
      textScaler: _textScaler,
      locale: _locale,
      textDirection: _textDirection,
      textAlign: _textAlign,
      maxWidth: constrainedWidth,
    );
    _setLayout(layout);
    size = constraints.constrain(_layout!.size);
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    return _layoutForIntrinsic(double.infinity).paragraph.minIntrinsicWidth;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    return _layoutForIntrinsic(double.infinity).paragraph.maxIntrinsicWidth;
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    return _layoutForIntrinsic(width).height;
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    return _layoutForIntrinsic(width).height;
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) {
    final layout = _layout;
    if (layout == null) {
      return null;
    }
    return switch (baseline) {
      TextBaseline.alphabetic =>
        layout.paragraph.alphabeticBaseline + layout.paragraphOffset.dy,
      TextBaseline.ideographic =>
        layout.paragraph.ideographicBaseline + layout.paragraphOffset.dy,
    };
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final layout = _layout;
    if (layout == null) {
      return;
    }
    layout.paintDecorations(context.canvas, offset, _style);
    context.canvas.drawParagraph(
      layout.paragraph,
      offset + layout.paragraphOffset,
    );
  }

  @override
  bool hitTestSelf(Offset position) {
    final layout = _layout;
    if (layout == null || layout.linkRanges.isEmpty) return false;
    return layout.linkUrlAt(position) != null;
  }

  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    assert(debugHandleEvent(event, entry));
    if (event is PointerDownEvent) {
      final layout = _layout;
      if (layout == null) return;
      final url = layout.linkUrlAt(event.localPosition);
      if (url == null) return;
      _tapRecognizer?.dispose();
      final recognizer = TapGestureRecognizer()
        ..onTapUp = (_) {
          _launchUrl(url);
        };
      recognizer.addPointer(event);
      _tapRecognizer = recognizer;
    }
  }

  void _launchUrl(String url) {
    final launchableUrl = _messageLaunchableUrl(url);
    if (launchableUrl == null) return;
    launchUrl(Uri.parse(launchableUrl), mode: LaunchMode.externalApplication);
  }

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    config
      ..label = _text
      ..textDirection = _textDirection;
  }

  // -- MouseTrackerAnnotation --

  @override
  MouseCursor get cursor => SystemMouseCursors.click;

  @override
  PointerEnterEventListener? get onEnter => null;

  @override
  PointerExitEventListener? get onExit => null;

  @override
  bool get validForMouseTracker => true;

  _MessageParagraphLayout _layoutForIntrinsic(double maxWidth) {
    final width = maxWidth.isFinite
        ? maxWidth.clamp(0.0, double.infinity).toDouble()
        : double.infinity;
    return _MessageParagraphCache.instance.obtain(
      cacheId: _cacheId,
      text: _text,
      formattedText: _formattedText,
      style: _style,
      textScaler: _textScaler,
      locale: _locale,
      textDirection: _textDirection,
      textAlign: _textAlign,
      maxWidth: width,
    );
  }

  void _setLayout(_MessageParagraphLayout layout) {
    if (identical(_layout, layout)) {
      return;
    }
    _clearLayout();
    _layout = layout..retain();
  }

  void _clearLayout() {
    final layout = _layout;
    if (layout == null) {
      return;
    }
    _layout = null;
    layout.release();
  }
}

class _MessageParagraphLayout {
  static const double quoteInset = 14;
  static const double quoteStrokeWidth = 3;

  final ui.Paragraph paragraph;
  final Size size;
  final Offset paragraphOffset;
  final List<_MessageTextRange> quoteRanges;
  final List<_MessageLinkRange> linkRanges;
  int _activeCount = 0;
  bool _isDisposed = false;

  _MessageParagraphLayout({
    required this.paragraph,
    required this.size,
    this.paragraphOffset = Offset.zero,
    this.quoteRanges = const [],
    this.linkRanges = const [],
  });

  /// Returns the URL of the link at the given local offset, or null.
  String? linkUrlAt(Offset localOffset) {
    if (linkRanges.isEmpty) return null;
    final textOffset = localOffset - paragraphOffset;
    final position = paragraph.getPositionForOffset(textOffset);
    final charIndex = position.offset;
    for (final range in linkRanges) {
      if (charIndex >= range.start && charIndex < range.end) {
        return range.url;
      }
    }
    return null;
  }

  double get height => size.height;

  bool get isActive => _activeCount > 0;

  void retain() {
    assert(!_isDisposed);
    _activeCount++;
  }

  void release() {
    assert(_activeCount > 0);
    _activeCount--;
    _MessageParagraphCache.instance.evictOverflow();
  }

  void dispose() {
    if (_isDisposed) {
      return;
    }
    _isDisposed = true;
    paragraph.dispose();
  }

  void paintDecorations(Canvas canvas, Offset offset, TextStyle style) {
    if (quoteRanges.isEmpty) {
      return;
    }

    final paint = Paint()
      ..color = (style.color ?? Colors.black).withValues(alpha: 0.45)
      ..strokeWidth = quoteStrokeWidth
      ..strokeCap = StrokeCap.round;
    final lineX = offset.dx + quoteStrokeWidth / 2;
    for (final range in quoteRanges) {
      final boxes = paragraph.getBoxesForRange(range.start, range.end);
      if (boxes.isEmpty) {
        continue;
      }
      final top =
          boxes
              .map((box) => box.top)
              .reduce((current, next) => current < next ? current : next) +
          offset.dy +
          paragraphOffset.dy +
          1;
      final bottom =
          boxes
              .map((box) => box.bottom)
              .reduce((current, next) => current > next ? current : next) +
          offset.dy +
          paragraphOffset.dy -
          1;
      if (bottom <= top) {
        continue;
      }
      canvas.drawLine(Offset(lineX, top), Offset(lineX, bottom), paint);
    }
  }
}

class _MessageParagraphCache {
  static const int _maxEntries = 1024;
  static final _MessageParagraphCache instance = _MessageParagraphCache._();

  final LinkedHashMap<_MessageParagraphKey, _MessageParagraphLayout> _layouts =
      LinkedHashMap<_MessageParagraphKey, _MessageParagraphLayout>();

  _MessageParagraphCache._();

  _MessageParagraphLayout obtain({
    required String cacheId,
    required String text,
    String? formattedText,
    required TextStyle style,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required double maxWidth,
  }) {
    final key = _key(
      cacheId: cacheId,
      text: text,
      formattedText: formattedText,
      style: style,
      textScaler: textScaler,
      locale: locale,
      textDirection: textDirection,
      textAlign: textAlign,
      maxWidth: maxWidth,
    );
    final cached = _layouts.remove(key);
    if (cached != null) {
      _layouts[key] = cached;
      return cached;
    }

    final layout = _buildLayout(
      text: text,
      formattedText: formattedText,
      style: style,
      textScaler: textScaler,
      locale: locale,
      textDirection: textDirection,
      textAlign: textAlign,
      maxWidth: maxWidth,
    );
    _layouts[key] = layout;
    evictOverflow();
    return layout;
  }

  bool contains({
    required String cacheId,
    required String text,
    String? formattedText,
    required TextStyle style,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required double maxWidth,
  }) {
    return _layouts.containsKey(
      _key(
        cacheId: cacheId,
        text: text,
        formattedText: formattedText,
        style: style,
        textScaler: textScaler,
        locale: locale,
        textDirection: textDirection,
        textAlign: textAlign,
        maxWidth: maxWidth,
      ),
    );
  }

  _MessageParagraphKey _key({
    required String cacheId,
    required String text,
    String? formattedText,
    required TextStyle style,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required double maxWidth,
  }) {
    return _MessageParagraphKey(
      cacheId: cacheId,
      text: text,
      formattedText: formattedText,
      style: style,
      textScaler: textScaler,
      locale: locale,
      textDirection: textDirection,
      textAlign: textAlign,
      widthBucket: _widthBucket(maxWidth),
    );
  }

  int _widthBucket(double width) {
    if (!width.isFinite) {
      return -1;
    }
    return (width * 10).round();
  }

  _MessageParagraphLayout _buildLayout({
    required String text,
    String? formattedText,
    required TextStyle style,
    required TextScaler textScaler,
    required Locale? locale,
    required TextDirection textDirection,
    required TextAlign textAlign,
    required double maxWidth,
  }) {
    final effectiveMaxWidth = maxWidth.isFinite
        ? maxWidth.clamp(0.0, double.infinity).toDouble()
        : double.infinity;
    final paragraphStyle = style.getParagraphStyle(
      textAlign: textAlign,
      textDirection: textDirection,
      textScaler: textScaler,
      locale: locale,
    );
    final markup = formattedText == null
        ? null
        : _MessageMarkupCache.instance.obtain(formattedText);
    final canParsePlainTextQuotes =
        markup == null ||
        (markup.quoteRanges.isEmpty &&
            markup.runs.isEmpty &&
            markup.linkRanges.isEmpty);
    final plainTextQuoteMarkup = canParsePlainTextQuotes
        ? _PlainTextQuoteParser(markup?.text ?? text).parse()
        : null;
    final hasPlainTextQuotes =
        plainTextQuoteMarkup?.quoteRanges.isNotEmpty == true;
    final paragraphText = hasPlainTextQuotes
        ? plainTextQuoteMarkup!.text
        : markup?.text ?? plainTextQuoteMarkup!.text;
    final shouldDetectPlainTextLinks = markup == null || hasPlainTextQuotes;
    final plainTextLinks = shouldDetectPlainTextLinks
        ? _detectPlainTextLinks(paragraphText)
        : const <_MessageLinkRange>[];
    final quoteRanges =
        (markup?.quoteRanges.isNotEmpty == true ? markup!.quoteRanges : null) ??
        plainTextQuoteMarkup?.quoteRanges ??
        const <_MessageTextRange>[];
    final quoteInset = quoteRanges.isNotEmpty
        ? _MessageParagraphLayout.quoteInset
        : 0.0;
    final paragraphMaxWidth = effectiveMaxWidth.isFinite
        ? (effectiveMaxWidth - quoteInset)
              .clamp(0.0, double.infinity)
              .toDouble()
        : effectiveMaxWidth;
    final builder = ui.ParagraphBuilder(paragraphStyle);
    if (markup != null && markup.runs.isNotEmpty) {
      var cursor = 0;
      for (final run in markup.runs) {
        if (run.start > cursor) {
          builder
            ..pushStyle(style.getTextStyle(textScaler: textScaler))
            ..addText(paragraphText.substring(cursor, run.start))
            ..pop();
        }
        builder
          ..pushStyle(
            _styleForMarkupRun(style, run).getTextStyle(textScaler: textScaler),
          )
          ..addText(paragraphText.substring(run.start, run.end))
          ..pop();
        cursor = run.end;
      }
      if (cursor < paragraphText.length) {
        builder
          ..pushStyle(style.getTextStyle(textScaler: textScaler))
          ..addText(paragraphText.substring(cursor));
      }
    } else if (plainTextLinks.isNotEmpty) {
      final linkStyle = style.copyWith(decoration: TextDecoration.underline);
      var cursor = 0;
      for (final link in plainTextLinks) {
        if (link.start > cursor) {
          builder
            ..pushStyle(style.getTextStyle(textScaler: textScaler))
            ..addText(paragraphText.substring(cursor, link.start))
            ..pop();
        }
        builder
          ..pushStyle(linkStyle.getTextStyle(textScaler: textScaler))
          ..addText(paragraphText.substring(link.start, link.end))
          ..pop();
        cursor = link.end;
      }
      if (cursor < paragraphText.length) {
        builder
          ..pushStyle(style.getTextStyle(textScaler: textScaler))
          ..addText(paragraphText.substring(cursor));
      }
    } else {
      builder
        ..pushStyle(style.getTextStyle(textScaler: textScaler))
        ..addText(paragraphText);
    }
    final paragraph = builder.build()
      ..layout(ui.ParagraphConstraints(width: paragraphMaxWidth));
    final paragraphWidth =
        _usesFullParagraphWidth(textAlign) && paragraphMaxWidth.isFinite
        ? paragraphMaxWidth
        : paragraphMaxWidth.isFinite
        ? paragraph.maxIntrinsicWidth.clamp(0.0, paragraphMaxWidth).toDouble()
        : paragraph.maxIntrinsicWidth;
    final width = paragraphWidth + quoteInset;
    final linkRanges = shouldDetectPlainTextLinks
        ? plainTextLinks
        : markup.linkRanges;
    return _MessageParagraphLayout(
      paragraph: paragraph,
      size: Size(width, paragraph.height),
      paragraphOffset: Offset(quoteInset, 0),
      quoteRanges: quoteRanges,
      linkRanges: linkRanges,
    );
  }

  static final RegExp _urlPattern = RegExp(
    r'https?://[^\s<>"\)\]]+',
    caseSensitive: false,
  );

  List<_MessageLinkRange> _detectPlainTextLinks(String text) {
    final matches = _urlPattern.allMatches(text);
    if (matches.isEmpty) return const [];
    return matches
        .map(
          (m) => _MessageLinkRange(
            start: m.start,
            end: m.end,
            url: text.substring(m.start, m.end),
          ),
        )
        .toList(growable: false);
  }

  TextStyle _styleForMarkupRun(TextStyle baseStyle, _MessageMarkupRun run) {
    final baseFontSize = baseStyle.fontSize ?? 14;
    final headingScale = switch (run.headingLevel) {
      1 => 1.6,
      2 => 1.45,
      3 => 1.3,
      4 => 1.18,
      5 => 1.08,
      6 => 1.0,
      _ => 1.0,
    };
    final decoration = <TextDecoration>[
      if (run.strike) TextDecoration.lineThrough,
      if (run.link) TextDecoration.underline,
    ];

    return baseStyle.copyWith(
      fontFamily: run.code ? 'monospace' : baseStyle.fontFamily,
      fontSize: baseFontSize * headingScale * (run.code ? 0.95 : 1.0),
      fontWeight: run.bold || run.headingLevel != null
          ? FontWeight.w700
          : baseStyle.fontWeight,
      fontStyle: run.italic ? FontStyle.italic : baseStyle.fontStyle,
      decoration: decoration.isEmpty
          ? baseStyle.decoration
          : TextDecoration.combine(decoration),
      height: run.headingLevel != null ? 1.2 : baseStyle.height,
    );
  }

  bool _usesFullParagraphWidth(TextAlign textAlign) {
    return switch (textAlign) {
      TextAlign.left ||
      TextAlign.right ||
      TextAlign.center ||
      TextAlign.justify => true,
      TextAlign.start || TextAlign.end => false,
    };
  }

  void evictOverflow() {
    if (_layouts.length <= _maxEntries) {
      return;
    }
    for (final key in List<_MessageParagraphKey>.of(_layouts.keys)) {
      if (_layouts.length <= _maxEntries) {
        return;
      }
      final layout = _layouts[key];
      if (layout == null || layout.isActive) {
        continue;
      }
      _layouts.remove(key);
      layout.dispose();
    }
  }
}

class _MessageParagraphKey {
  final String cacheId;
  final String text;
  final String? formattedText;
  final TextStyle style;
  final TextScaler textScaler;
  final Locale? locale;
  final TextDirection textDirection;
  final TextAlign textAlign;
  final int widthBucket;

  const _MessageParagraphKey({
    required this.cacheId,
    required this.text,
    required this.formattedText,
    required this.style,
    required this.textScaler,
    required this.locale,
    required this.textDirection,
    required this.textAlign,
    required this.widthBucket,
  });

  @override
  bool operator ==(Object other) {
    return other is _MessageParagraphKey &&
        cacheId == other.cacheId &&
        text == other.text &&
        formattedText == other.formattedText &&
        style == other.style &&
        textScaler == other.textScaler &&
        locale == other.locale &&
        textDirection == other.textDirection &&
        textAlign == other.textAlign &&
        widthBucket == other.widthBucket;
  }

  @override
  int get hashCode => Object.hash(
    cacheId,
    text,
    formattedText,
    style,
    textScaler,
    locale,
    textDirection,
    textAlign,
    widthBucket,
  );
}

class _MessageLinkRange {
  final int start;
  final int end;
  final String url;

  const _MessageLinkRange({
    required this.start,
    required this.end,
    required this.url,
  });
}

String? _messageLaunchableUrl(String? url) {
  final trimmedUrl = url?.trim();
  if (trimmedUrl == null || trimmedUrl.isEmpty) {
    return null;
  }

  final uri = Uri.tryParse(trimmedUrl);
  if (uri == null || uri.host.isEmpty) {
    return null;
  }

  final scheme = uri.scheme.toLowerCase();
  return switch (scheme) {
    'http' || 'https' => trimmedUrl,
    _ => null,
  };
}

class _MessageMarkup {
  final String text;
  final List<_MessageMarkupRun> runs;
  final List<_MessageTextRange> quoteRanges;
  final List<_MessageLinkRange> linkRanges;

  const _MessageMarkup({
    required this.text,
    required this.runs,
    required this.quoteRanges,
    required this.linkRanges,
  });
}

class _MessageTextRange {
  final int start;
  final int end;

  const _MessageTextRange({required this.start, required this.end});
}

class _PlainTextQuoteMarkup {
  final String text;
  final List<_MessageTextRange> quoteRanges;

  const _PlainTextQuoteMarkup({required this.text, required this.quoteRanges});
}

class _PlainTextQuoteParser {
  final String text;

  const _PlainTextQuoteParser(this.text);

  _PlainTextQuoteMarkup parse() {
    final buffer = StringBuffer();
    final quoteRanges = <_MessageTextRange>[];
    var hasQuoteLine = false;
    int? quoteStart;
    var index = 0;

    void closeQuoteRange() {
      final start = quoteStart;
      if (start == null) {
        return;
      }
      var end = buffer.length;
      final parsedText = buffer.toString();
      while (end > start && parsedText.codeUnitAt(end - 1) == 0x0a) {
        end--;
      }
      if (start < end) {
        quoteRanges.add(_MessageTextRange(start: start, end: end));
      }
      quoteStart = null;
    }

    while (index < text.length) {
      final lineStart = index;
      while (index < text.length) {
        final codeUnit = text.codeUnitAt(index);
        if (codeUnit == 0x0a || codeUnit == 0x0d) {
          break;
        }
        index++;
      }

      final line = text.substring(lineStart, index);
      final quotePrefixLength = _quotePrefixLength(line);
      if (quotePrefixLength == null) {
        closeQuoteRange();
        buffer.write(line);
      } else {
        hasQuoteLine = true;
        quoteStart ??= buffer.length;
        buffer.write(line.substring(quotePrefixLength));
      }

      if (index < text.length) {
        final codeUnit = text.codeUnitAt(index);
        if (codeUnit == 0x0d &&
            index + 1 < text.length &&
            text.codeUnitAt(index + 1) == 0x0a) {
          index += 2;
        } else {
          index++;
        }
        buffer.write('\n');
      }
    }

    closeQuoteRange();
    if (!hasQuoteLine) {
      return _PlainTextQuoteMarkup(text: text, quoteRanges: const []);
    }

    return _PlainTextQuoteMarkup(
      text: buffer.toString(),
      quoteRanges: quoteRanges,
    );
  }

  int? _quotePrefixLength(String line) {
    var index = 0;
    var leadingSpaces = 0;
    while (index < line.length &&
        leadingSpaces < 3 &&
        line.codeUnitAt(index) == 0x20) {
      index++;
      leadingSpaces++;
    }
    if (index >= line.length || line.codeUnitAt(index) != 0x3e) {
      return null;
    }
    index++;
    if (index < line.length && line.codeUnitAt(index) == 0x20) {
      index++;
    }
    return index;
  }
}

class _MessageMarkupRun {
  final int start;
  final int end;
  final bool bold;
  final bool italic;
  final bool strike;
  final bool code;
  final bool link;
  final String? linkUrl;
  final bool quote;
  final int? headingLevel;

  const _MessageMarkupRun({
    required this.start,
    required this.end,
    required this.bold,
    required this.italic,
    required this.strike,
    required this.code,
    required this.link,
    this.linkUrl,
    required this.quote,
    required this.headingLevel,
  });
}

class _MessageMarkupCache {
  static const int _maxEntries = 1024;
  static final _MessageMarkupCache instance = _MessageMarkupCache._();

  final LinkedHashMap<String, _MessageMarkup> _markups =
      LinkedHashMap<String, _MessageMarkup>();

  _MessageMarkupCache._();

  _MessageMarkup obtain(String html) {
    final cached = _markups.remove(html);
    if (cached != null) {
      _markups[html] = cached;
      return cached;
    }

    final markup = _MessageHtmlParser(html).parse();
    _markups[html] = markup;
    while (_markups.length > _maxEntries) {
      _markups.remove(_markups.keys.first);
    }
    return markup;
  }

  String plainText(String html) {
    return obtain(html).text;
  }
}

class _MessageHtmlParser {
  final String html;
  final StringBuffer _buffer = StringBuffer();
  final List<_MessageMarkupRun> _runs = [];
  final List<_MessageTextRange> _quoteRanges = [];
  final List<_MessageMarkupStyle> _styleStack = [const _MessageMarkupStyle()];
  final List<int> _quoteStartStack = [];

  _MessageHtmlParser(this.html);

  _MessageMarkup parse() {
    var index = 0;
    while (index < html.length) {
      final char = html.codeUnitAt(index);
      if (char == 0x3c) {
        final tagEnd = html.indexOf('>', index + 1);
        if (tagEnd == -1) {
          _appendText(html.substring(index));
          break;
        }
        _handleTag(html.substring(index + 1, tagEnd));
        index = tagEnd + 1;
      } else {
        final nextTag = html.indexOf('<', index);
        final end = nextTag == -1 ? html.length : nextTag;
        _appendText(html.substring(index, end));
        index = end;
      }
    }
    while (_quoteStartStack.isNotEmpty) {
      _closeQuoteRange();
    }

    final text = _trimTrailingNewlines(_buffer.toString());
    final runs = _runs
        .where((run) => run.start < run.end && run.start < text.length)
        .map((run) {
          final linkUrl = run.link ? _messageLaunchableUrl(run.linkUrl) : null;
          return _MessageMarkupRun(
            start: run.start,
            end: run.end.clamp(0, text.length).toInt(),
            bold: run.bold,
            italic: run.italic,
            strike: run.strike,
            code: run.code,
            link: linkUrl != null,
            linkUrl: linkUrl,
            quote: run.quote,
            headingLevel: run.headingLevel,
          );
        })
        .where((run) => run.start < run.end)
        .toList(growable: false);
    final quoteRanges = _quoteRanges
        .where((range) => range.start < range.end && range.start < text.length)
        .map(
          (range) => _MessageTextRange(
            start: range.start,
            end: range.end.clamp(0, text.length).toInt(),
          ),
        )
        .where((range) => range.start < range.end)
        .toList(growable: false);
    final linkRanges = runs
        .where((run) => run.link && run.linkUrl != null)
        .map(
          (run) => _MessageLinkRange(
            start: run.start,
            end: run.end,
            url: run.linkUrl!,
          ),
        )
        .toList(growable: false);
    return _MessageMarkup(
      text: text,
      runs: runs,
      quoteRanges: quoteRanges,
      linkRanges: linkRanges,
    );
  }

  void _handleTag(String rawTag) {
    final trimmed = rawTag.trim();
    if (trimmed.isEmpty || trimmed.startsWith('!')) {
      return;
    }

    final isClosing = trimmed.startsWith('/');
    final isSelfClosing = trimmed.endsWith('/');
    final body = isClosing
        ? trimmed.substring(1).trimLeft()
        : trimmed.substring(0, isSelfClosing ? trimmed.length - 1 : null);
    final tagName = _tagName(body).toLowerCase();
    if (tagName.isEmpty) {
      return;
    }

    if (isClosing) {
      _closeTag(tagName);
      return;
    }

    _openTag(tagName, body);
    if (isSelfClosing && tagName != 'br') {
      _closeTag(tagName);
    }
  }

  void _openTag(String tagName, String rawBody) {
    switch (tagName) {
      case 'br':
        _appendNewline();
      case 'p' || 'div':
        _appendBlockBreak();
        _pushStyle(_style);
      case 'blockquote':
        _appendBlockBreak();
        _quoteStartStack.add(_buffer.length);
        _pushStyle(_style.copyWith(quote: true));
      case 'pre':
        _appendBlockBreak();
        _pushStyle(_style.copyWith(code: true, preserveWhitespace: true));
      case 'code':
        _pushStyle(_style.copyWith(code: true));
      case 'b' || 'strong':
        _pushStyle(_style.copyWith(bold: true));
      case 'i' || 'em':
        _pushStyle(_style.copyWith(italic: true));
      case 'del' || 's' || 'strike':
        _pushStyle(_style.copyWith(strike: true));
      case 'a':
        final href = _extractAttribute(rawBody, 'href');
        _pushStyle(_style.copyWith(link: true, linkUrl: href));
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        _appendBlockBreak();
        _pushStyle(
          _style.copyWith(
            bold: true,
            headingLevel: int.tryParse(tagName.substring(1)),
          ),
        );
      case 'li':
        _appendBlockBreak();
        _appendText('- ');
        _pushStyle(_style);
      case 'ul' || 'ol':
        _appendBlockBreak();
        _pushStyle(_style);
      default:
        _pushStyle(_style);
    }
  }

  void _closeTag(String tagName) {
    switch (tagName) {
      case 'p' || 'div' || 'blockquote' || 'pre' || 'li':
        if (tagName == 'blockquote') {
          _closeQuoteRange();
        }
        _popStyle();
        _appendBlockBreak();
      case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
        _popStyle();
        _appendBlockBreak();
      case 'br':
        _appendNewline();
      default:
        _popStyle();
    }
  }

  _MessageMarkupStyle get _style => _styleStack.last;

  void _pushStyle(_MessageMarkupStyle style) {
    _styleStack.add(style);
  }

  void _popStyle() {
    if (_styleStack.length > 1) {
      _styleStack.removeLast();
    }
  }

  void _appendText(String rawText) {
    if (rawText.isEmpty) {
      return;
    }
    final text = _style.preserveWhitespace
        ? _decodeEntities(rawText)
        : _decodeEntities(rawText).replaceAll(RegExp(r'\s+'), ' ');
    if (text.isEmpty) {
      return;
    }

    final start = _buffer.length;
    _buffer.write(text);
    final end = _buffer.length;
    final style = _style;
    if (style.hasFormatting) {
      _runs.add(
        _MessageMarkupRun(
          start: start,
          end: end,
          bold: style.bold,
          italic: style.italic,
          strike: style.strike,
          code: style.code,
          link: style.link,
          linkUrl: style.linkUrl,
          quote: style.quote,
          headingLevel: style.headingLevel,
        ),
      );
    }
  }

  void _appendNewline() {
    if (_buffer.isEmpty || _buffer.toString().endsWith('\n')) {
      return;
    }
    _buffer.write('\n');
  }

  void _appendBlockBreak() {
    if (_buffer.isEmpty) {
      return;
    }
    final text = _buffer.toString();
    if (text.endsWith('\n\n')) {
      return;
    }
    if (text.endsWith('\n')) {
      _buffer.write('\n');
    } else {
      _buffer.write('\n\n');
    }
  }

  String _tagName(String body) {
    final match = RegExp(r'^[A-Za-z][A-Za-z0-9]*').firstMatch(body);
    return match?.group(0) ?? '';
  }

  String _decodeEntities(String text) {
    return text
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&nbsp;', ' ');
  }

  String? _extractAttribute(String body, String attribute) {
    final pattern = RegExp(
      attribute + r'''\s*=\s*["']([^"']*)["']''',
      caseSensitive: false,
    );
    return pattern.firstMatch(body)?.group(1);
  }

  String _trimTrailingNewlines(String text) {
    var end = text.length;
    while (end > 0 && text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    return text.substring(0, end);
  }

  void _closeQuoteRange() {
    if (_quoteStartStack.isEmpty) {
      return;
    }
    final start = _quoteStartStack.removeLast();
    var end = _buffer.length;
    final text = _buffer.toString();
    while (end > start && text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    if (start < end) {
      _quoteRanges.add(_MessageTextRange(start: start, end: end));
    }
  }
}

class _MessageMarkupStyle {
  final bool bold;
  final bool italic;
  final bool strike;
  final bool code;
  final bool link;
  final String? linkUrl;
  final bool quote;
  final bool preserveWhitespace;
  final int? headingLevel;

  const _MessageMarkupStyle({
    this.bold = false,
    this.italic = false,
    this.strike = false,
    this.code = false,
    this.link = false,
    this.linkUrl,
    this.quote = false,
    this.preserveWhitespace = false,
    this.headingLevel,
  });

  bool get hasFormatting =>
      bold || italic || strike || code || link || quote || headingLevel != null;

  _MessageMarkupStyle copyWith({
    bool? bold,
    bool? italic,
    bool? strike,
    bool? code,
    bool? link,
    String? linkUrl,
    bool? quote,
    bool? preserveWhitespace,
    int? headingLevel,
  }) {
    return _MessageMarkupStyle(
      bold: bold ?? this.bold,
      italic: italic ?? this.italic,
      strike: strike ?? this.strike,
      code: code ?? this.code,
      link: link ?? this.link,
      linkUrl: linkUrl ?? this.linkUrl,
      quote: quote ?? this.quote,
      preserveWhitespace: preserveWhitespace ?? this.preserveWhitespace,
      headingLevel: headingLevel ?? this.headingLevel,
    );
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
  final bool isPickingImages;
  final VoidCallback onSend;
  final Future<void> Function() onPickImages;

  const _ComposeBar({
    required this.textController,
    required this.focusNode,
    required this.canSend,
    required this.isPickingImages,
    required this.onSend,
    required this.onPickImages,
  });

  Future<void> _showAttachmentMenu(BuildContext context) async {
    final renderBox = context.findRenderObject() as RenderBox;
    final offset = renderBox.localToGlobal(Offset.zero);

    final action = await showMenu<String>(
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
    if (action == 'image') {
      await onPickImages();
    }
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
                  onPressed: isPickingImages
                      ? null
                      : () => _showAttachmentMenu(buttonContext),
                  icon: isPickingImages
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.add),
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
