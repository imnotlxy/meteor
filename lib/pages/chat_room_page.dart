import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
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
    RequestChatMessages(roomId: widget.roomId).sendSignalToRust();
  }

  @override
  void dispose() {
    _messagesSubscription.cancel();
    _messagesDiffSubscription.cancel();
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
                      extentRevision: _messageExtentRevision,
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

class _MessageList extends StatefulWidget {
  final String roomId;
  final List<ChatMessage> messages;
  final int extentRevision;
  final List<String> typingUsers;
  final ScrollController scrollController;
  final bool isLoadingPreviousMessages;
  final bool hasMorePreviousMessages;

  const _MessageList({
    required this.roomId,
    required this.messages,
    required this.extentRevision,
    required this.typingUsers,
    required this.scrollController,
    required this.isLoadingPreviousMessages,
    required this.hasMorePreviousMessages,
  });

  @override
  State<_MessageList> createState() => _MessageListState();
}

class _MessageListState extends State<_MessageList> {
  static const double _viewportMaterializedCacheExtent = 96;
  static const double _viewportCacheExtent = 640;
  static const EdgeInsets _viewportPadding = EdgeInsets.fromLTRB(12, 8, 12, 12);

  final _HistoryGeometry _geometry = _HistoryGeometry();
  final _HistoryExtentEstimator _extentEstimator = _HistoryExtentEstimator();
  ViewportOffset? _viewportOffset;
  double _viewportHeight = 0;
  int _visibleFirstIndex = 0;
  int _visibleLastIndex = -1;
  int _materializedFirstIndex = 0;
  int _materializedLastIndex = -1;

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
    _refreshVisibleRange(
      viewportHeight: constraints.maxHeight.isFinite
          ? constraints.maxHeight
          : MediaQuery.heightOf(context),
      notify: false,
    );

    final children = <Widget>[];
    if (_visibleFirstIndex <= _visibleLastIndex) {
      final materializedFirstIndex =
          _visibleFirstIndex > _materializedFirstIndex
          ? _visibleFirstIndex
          : _materializedFirstIndex;
      final materializedLastIndex = _visibleLastIndex < _materializedLastIndex
          ? _visibleLastIndex
          : _materializedLastIndex;

      if (materializedFirstIndex > materializedLastIndex) {
        children.add(
          _buildEstimatedRangeItem(_visibleFirstIndex, _visibleLastIndex),
        );
      } else {
        if (_visibleFirstIndex < materializedFirstIndex) {
          children.add(
            _buildEstimatedRangeItem(
              _visibleFirstIndex,
              materializedFirstIndex - 1,
            ),
          );
        }

        for (
          var index = materializedFirstIndex;
          index <= materializedLastIndex;
          index++
        ) {
          children.add(
            _HistoryViewportItem(
              key: ValueKey('history-item-$index'),
              index: index,
              child: _buildItem(
                index,
                showHistoryStatus,
                maxBubbleWidth,
                messageTextStyles,
              ),
            ),
          );
        }

        if (materializedLastIndex < _visibleLastIndex) {
          children.add(
            _buildEstimatedRangeItem(
              materializedLastIndex + 1,
              _visibleLastIndex,
            ),
          );
        }
      }
    }

    return _HistoryViewport(
      offset: offset,
      geometry: _geometry,
      cacheExtent: _viewportCacheExtent,
      children: children,
    );
  }

  Widget _buildEstimatedRangeItem(int startIndex, int endIndex) {
    return _HistoryViewportItem(
      key: ValueKey('history-spacer-$startIndex-$endIndex'),
      index: startIndex,
      endIndex: endIndex,
      reportsExtent: false,
      child: SizedBox(height: _geometry.extentOfRange(startIndex, endIndex)),
    );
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
  }

  void _handleGeometryChanged() {
    _refreshVisibleRange();
  }

  void _refreshVisibleRange({double? viewportHeight, bool notify = true}) {
    if (viewportHeight != null) {
      _viewportHeight = viewportHeight;
    }

    if (_geometry.itemCount <= 0 || _viewportHeight <= 0) {
      _setVisibleRange(0, -1, 0, -1, notify: notify);
      return;
    }

    final offset = _viewportOffset;
    final pixels = offset != null && offset.hasPixels ? offset.pixels : 0.0;
    final visibleStart = (pixels - _viewportCacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final visibleEnd = pixels + _viewportHeight + _viewportCacheExtent;
    final firstIndex = _geometry.indexAtOffset(visibleStart);
    final lastIndex = _geometry.indexAtOffset(visibleEnd);

    final materializedStart = (pixels - _viewportMaterializedCacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final materializedEnd =
        pixels + _viewportHeight + _viewportMaterializedCacheExtent;
    final materializedFirstIndex = _geometry.indexAtOffset(materializedStart);
    final materializedLastIndex = _geometry.indexAtOffset(materializedEnd);
    _setVisibleRange(
      firstIndex,
      lastIndex,
      materializedFirstIndex,
      materializedLastIndex,
      notify: notify,
    );
  }

  void _setVisibleRange(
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
      return;
    }

    void updateVisibleRange() {
      _visibleFirstIndex = firstIndex;
      _visibleLastIndex = lastIndex;
      _materializedFirstIndex = materializedFirstIndex;
      _materializedLastIndex = materializedLastIndex;
    }

    if (notify && mounted) {
      setState(updateVisibleRange);
    } else {
      updateVisibleRange();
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

    final messageMetrics = _messageMetricsForViewportIndex(index);
    if (messageMetrics == null) {
      return const SizedBox.shrink();
    }

    final message = messageMetrics.message;
    return Padding(
      key: ValueKey(message.id),
      padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
      child: message.isSystem
          ? _SystemTimelineEvent(message: message)
          : _MessageBubble(
              roomId: widget.roomId,
              message: message,
              maxBubbleWidth: maxBubbleWidth,
              textStyles: messageTextStyles,
              showSenderName: messageMetrics.isFirstInGroup,
              showAvatar: !message.isMe && messageMetrics.isFirstInGroup,
              isFirstInGroup: messageMetrics.isFirstInGroup,
              isLastInGroup: messageMetrics.isLastInGroup,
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

class _HistoryViewport extends MultiChildRenderObjectWidget {
  final ViewportOffset offset;
  final _HistoryGeometry geometry;
  final double cacheExtent;

  const _HistoryViewport({
    required this.offset,
    required this.geometry,
    required this.cacheExtent,
    required super.children,
  });

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderHistoryViewport(
      offset: offset,
      geometry: geometry,
      cacheExtent: cacheExtent,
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
      ..cacheExtent = cacheExtent;
  }
}

class _HistoryViewportItem
    extends ParentDataWidget<_HistoryViewportParentData> {
  final int index;
  final int? endIndex;
  final bool reportsExtent;

  const _HistoryViewportItem({
    super.key,
    required this.index,
    this.endIndex,
    this.reportsExtent = true,
    required super.child,
  });

  @override
  void applyParentData(RenderObject renderObject) {
    final parentData = renderObject.parentData! as _HistoryViewportParentData;
    final effectiveEndIndex = endIndex ?? index;
    if (parentData.index == index &&
        parentData.endIndex == effectiveEndIndex &&
        parentData.reportsExtent == reportsExtent) {
      return;
    }

    parentData.index = index;
    parentData.endIndex = effectiveEndIndex;
    parentData.reportsExtent = reportsExtent;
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
  int endIndex = 0;
  bool reportsExtent = true;
}

class _RenderHistoryViewport extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _HistoryViewportParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _HistoryViewportParentData> {
  ViewportOffset _offset;
  _HistoryGeometry _geometry;
  double _cacheExtent;

  _RenderHistoryViewport({
    required ViewportOffset offset,
    required _HistoryGeometry geometry,
    required double cacheExtent,
  }) : _offset = offset,
       _geometry = geometry,
       _cacheExtent = cacheExtent;

  set offset(ViewportOffset value) {
    if (_offset == value) {
      return;
    }

    _offset.removeListener(_handleOffsetChanged);
    _offset = value;
    _offset.addListener(_handleOffsetChanged);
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
    markNeedsLayout();
  }

  set cacheExtent(double value) {
    if (_cacheExtent == value) {
      return;
    }

    _cacheExtent = value;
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
    markNeedsPaint();
  }

  void _handleGeometryChanged() {
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! _HistoryViewportParentData) {
      child.parentData = _HistoryViewportParentData();
    }
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    if (!size.isFinite) {
      size = constraints.constrain(const Size(0, 0));
    }

    _offset.applyViewportDimension(size.height);
    _offset.applyContentDimensions(
      0,
      (_geometry.estimatedTotalExtent - size.height).clamp(0, double.infinity),
    );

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
      if (parentData.reportsExtent) {
        _geometry.recordMeasuredExtent(
          parentData.index,
          child.size.height,
          notify: false,
        );
      }
      child = parentData.nextSibling;
    }

    _offset.applyContentDimensions(
      0,
      (_geometry.estimatedTotalExtent - size.height).clamp(0, double.infinity),
    );

    child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      final itemEndOffset = _geometry.offsetOf(parentData.endIndex + 1);
      parentData.offset = Offset(0, size.height - itemEndOffset);
      child = parentData.nextSibling;
    }

    _requestWindowRefreshIfNeeded();
  }

  void _requestWindowRefreshIfNeeded() {
    final first = firstChild;
    final last = lastChild;
    if (first == null || last == null) {
      return;
    }

    final firstParentData = first.parentData! as _HistoryViewportParentData;
    final lastParentData = last.parentData! as _HistoryViewportParentData;
    final desiredStart = (_offset.pixels - _cacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final desiredEnd = _offset.pixels + size.height + _cacheExtent;
    final mountedStart = _geometry.offsetOf(firstParentData.index);
    final mountedEnd = _geometry.offsetOf(lastParentData.endIndex + 1);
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
      position: Offset(position.dx, position.dy - _offset.pixels),
    );
  }

  void _paintVisibleChildren(PaintingContext context, Offset offset) {
    final scrollTranslation = Offset(0, _offset.pixels);
    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      context.paintChild(child, offset + parentData.offset + scrollTranslation);
      child = parentData.nextSibling;
    }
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
      message.body,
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
    final bodyStyle = message.isMe ? _bodyStyle : _incomingBodyStyle;
    final textHeight = _estimateTextHeight(
      message.body,
      bodyStyle,
      maxWidth: maxBubbleWidth - _bubbleHorizontalPadding,
    );
    final bubbleHeight = textHeight + _bubbleVerticalPadding;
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

class _MessageTextStyles {
  final TextStyle outgoingBodyStyle;
  final TextStyle incomingBodyStyle;
  final TextStyle senderStyle;

  const _MessageTextStyles({
    required this.outgoingBodyStyle,
    required this.incomingBodyStyle,
    required this.senderStyle,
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
    );
  }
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

  const _MessageBubble({
    required this.roomId,
    required this.message,
    required this.maxBubbleWidth,
    required this.textStyles,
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
    final bodyStyle = isMe
        ? textStyles.outgoingBodyStyle
        : textStyles.incomingBodyStyle;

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
                      style: textStyles.senderStyle,
                    ),
                  ),
                if (showSenderName && isMe)
                  Padding(
                    padding: const EdgeInsets.only(right: 12, bottom: 4),
                    child: Text(
                      message.senderName,
                      style: textStyles.senderStyle,
                    ),
                  ),
                ConstrainedBox(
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
                    child: Text(message.body, style: bodyStyle),
                  ),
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
