part of 'chat_room_page.dart';

class _MessageList extends StatefulWidget {
  final String roomId;
  final String? threadRootEventId;

  /// The event the shown focused timeline was loaded around, if any.
  final String? focusedEventId;
  final List<ChatMessage> messages;

  /// The messages a reply can quote, which include hidden deleted ones.
  final List<ChatMessage> replyTargets;
  final int extentRevision;
  final int messageRevision;
  final int interactionRevision;
  final Map<String, List<_ReadReceiptUser>> readReceiptsByMessageId;
  final List<String> typingUsers;
  final ScrollController scrollController;
  final bool isLoadingPreviousMessages;
  final bool hasMorePreviousMessages;
  final bool hasPreviousMessagesLoadFailed;
  final VoidCallback onRetryPreviousMessages;
  final double chatFontScale;
  final ValueChanged<ChatMessage> onOpenUserProfile;
  final ValueChanged<String> onOpenUserProfileByUserId;
  final ValueChanged<ChatMessage> onMention;
  final ValueChanged<ChatMessage> onOpenImage;
  final ValueChanged<ChatMessage> onReplyToMessage;
  final ValueChanged<ChatMessage> onEditMessage;
  final MessageSelectionController selection;
  final ValueChanged<ChatMessage> onSelectMessage;
  final ValueChanged<String> onOpenReplyTarget;

  /// Fetches the quote of the reply with this event id; `false` when the
  /// timeline does not hold the reply yet.
  final Future<bool> Function(String replyEventId) onReplyDetailsNeeded;

  /// Changes whenever another timeline instance is shown, which the reply
  /// quotes requested so far were not requested of.
  final int timelineGeneration;
  final bool Function(String eventId, String key) isReactionTogglePending;
  final void Function(String eventId, String key, {String? shortcode})
  onToggleReaction;
  final void Function(String pollEventId, String answerId) onVotePoll;
  final ValueChanged<String> onEndPoll;

  /// Both `null` inside a thread view, which cannot nest threads.
  final ValueChanged<String>? onOpenThread;
  final ValueChanged<String>? onReplyInThread;

  const _MessageList({
    super.key,
    required this.roomId,
    required this.threadRootEventId,
    this.focusedEventId,
    required this.messages,
    required this.replyTargets,
    required this.extentRevision,
    required this.messageRevision,
    required this.interactionRevision,
    required this.readReceiptsByMessageId,
    required this.typingUsers,
    required this.scrollController,
    required this.isLoadingPreviousMessages,
    required this.hasMorePreviousMessages,
    required this.hasPreviousMessagesLoadFailed,
    required this.onRetryPreviousMessages,
    required this.chatFontScale,
    required this.onOpenUserProfile,
    required this.onOpenUserProfileByUserId,
    required this.onMention,
    required this.onOpenImage,
    required this.onReplyToMessage,
    required this.onEditMessage,
    required this.selection,
    required this.onSelectMessage,
    required this.onOpenReplyTarget,
    required this.onReplyDetailsNeeded,
    required this.timelineGeneration,
    required this.isReactionTogglePending,
    required this.onToggleReaction,
    required this.onVotePoll,
    required this.onEndPoll,
    required this.onOpenThread,
    required this.onReplyInThread,
  });

  @override
  State<_MessageList> createState() => _MessageListState();
}

class _MessageListState extends State<_MessageList> {
  static const int _preloadedScreensCount = 4;
  static const int _maxNewItemsPerFrame = 8;
  static const double _viewportMaterializedCacheScreens = 1;
  static const EdgeInsets _viewportPadding = EdgeInsets.fromLTRB(12, 8, 12, 12);
  static const ScrollPhysics _scrollPhysics = BouncingScrollPhysics(
    parent: AlwaysScrollableScrollPhysics(),
  );

  final _HistoryGeometry _geometry = _HistoryGeometry();
  final _HistoryExtentEstimator _extentEstimator = _HistoryExtentEstimator();
  // Scroll-driven materialization changes only rebuild the viewport subtree
  // (via this notifier), never the LayoutBuilder/Scrollable above it.
  final ValueNotifier<int> _materializedRevision = ValueNotifier(0);
  // Bubble widgets are reused by identity across viewport rebuilds so that
  // messages which stay materialized and unchanged are not rebuilt or relaid
  // out, even when the surrounding list changes (pagination, receipts, ...).
  final Map<Key, _CachedHistoryItem> _itemCache = {};
  // Keys of the rows mounted by the previous viewport build. A row that is
  // already on screen or already mounted must never be skipped by the
  // per-frame materialization budget, or it would blink out for a frame.
  Set<Key> _mountedItemKeys = const {};
  int? _itemCacheFingerprint;
  // Snapshot of the message list (and read receipt rows) the geometry was last
  // configured with. Used to find how many of the newest messages survived a
  // history insert unchanged, and to carry measured extents over to the rows
  // that are identical after any other data change.
  List<ChatMessage> _geometryMessagesSnapshot = const [];
  Map<String, int> _geometryMessageIndexById = const {};
  Map<String, int> _geometryReadReceiptCounts = const {};
  int? _geometryMessagesRevision;
  int? _geometryDataToken;
  int _stableNewestMessageCount = 0;
  bool _deferredMaterializationScheduled = false;
  ViewportOffset? _viewportOffset;
  double _viewportHeight = 0;
  int _visibleFirstIndex = 0;
  int _visibleLastIndex = -1;
  int _materializedFirstIndex = 0;
  int _materializedLastIndex = -1;
  bool _viewportMaintenanceScheduled = false;
  List<ChatMessage>? _replyLookupSource;
  int? _replyLookupRevision;
  Map<String, ChatMessage> _replyLookupByEventId = const {};

  /// Replies whose quote was requested while the SDK had none; a reply is
  /// dropped once the SDK has one. Both sets hold for the timeline instance
  /// of [_MessageList.timelineGeneration] only.
  final Set<String> _replyDetailsRequested = {};

  /// Replies whose quote could not even be requested, which isn't retried.
  final Set<String> _replyDetailsFailed = {};
  static const int _maxRevealAttempts = 3;
  int _revealGeneration = 0;

  /// Flashes the message the user jumped to; see [scrollToMessage].
  final _JumpHighlightController jumpHighlight = _JumpHighlightController();

  bool scrollToMessageWithEventId(String eventId, {bool animate = true}) {
    final message = _messagesByEventId()[eventId];
    if (message == null) {
      return false;
    }
    return scrollToMessage(message.id, animate: animate);
  }

  /// Brings the message into view and then briefly highlights it, so the
  /// user can tell which one they jumped to. A fully visible message is only
  /// highlighted; any other is centered, or aligned to the top of the
  /// viewport when it is taller. Returns false when the message is not in the
  /// list (yet).
  bool scrollToMessage(String messageId, {bool animate = true}) {
    if (_messageIndexOf(messageId) < 0 ||
        !widget.scrollController.hasClients ||
        _geometry.itemCount <= 0) {
      return false;
    }
    final generation = ++_revealGeneration;
    unawaited(_revealMessage(messageId, animate: animate, generation));
    return true;
  }

  Future<void> _revealMessage(
    String messageId,
    int generation, {
    required bool animate,
  }) async {
    final controller = widget.scrollController;
    // Rows far from the viewport only have estimated extents until they are
    // laid out, so the first scroll can land a little off; a couple of jumps
    // after the rows got measured settle it.
    for (var attempt = 0; attempt < _maxRevealAttempts; attempt++) {
      final target = _revealOffsetOf(messageId);
      if (target == null || !controller.hasClients) {
        break;
      }
      _geometry.requestWindowRefresh();
      _scheduleViewportMaintenance();
      if (animate && attempt == 0) {
        await _animateRevealScroll(target);
        if (!mounted || generation != _revealGeneration) {
          return;
        }
        // The user grabbed the list during the animation; leave it there.
        if (!controller.hasClients ||
            (controller.position.pixels - target).abs() > 1) {
          break;
        }
      } else {
        controller.jumpTo(target);
      }
      await SchedulerBinding.instance.endOfFrame;
      if (!mounted || generation != _revealGeneration) {
        return;
      }
    }
    jumpHighlight.flash(messageId);
  }

  Future<void> _animateRevealScroll(double target) async {
    final controller = widget.scrollController;
    final viewportHeight = _effectiveViewportHeight;
    final distance = target - controller.position.pixels;
    // Animating across many screens would lay out every message in between;
    // skipping to a screen away keeps the motion without that cost.
    if (distance.abs() > viewportHeight * 2) {
      controller.jumpTo(target - viewportHeight * distance.sign);
      await SchedulerBinding.instance.endOfFrame;
      if (!mounted || !controller.hasClients) {
        return;
      }
    }
    await controller.animateTo(
      target,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
    );
  }

  double get _effectiveViewportHeight => _viewportHeight > 0
      ? _viewportHeight
      : widget.scrollController.position.viewportDimension;

  int _messageIndexOf(String messageId) =>
      widget.messages.indexWhere((message) => message.id == messageId);

  /// The scroll offset that reveals the message, or null when it is already
  /// fully visible or no longer in the list.
  double? _revealOffsetOf(String messageId) {
    final messageIndex = _messageIndexOf(messageId);
    if (messageIndex < 0) {
      return null;
    }
    final viewportIndex = widget.messages.length - messageIndex + 1;
    final viewportHeight = _effectiveViewportHeight;
    final itemStart = _geometry.offsetOf(viewportIndex);
    final itemEnd = _geometry.offsetOf(viewportIndex + 1);
    final itemExtent = itemEnd - itemStart;
    final currentPixels = widget.scrollController.position.pixels;
    if (_isMessageFullyVisible(
      itemStart: itemStart,
      itemEnd: itemEnd,
      viewportStart: currentPixels,
      viewportHeight: viewportHeight,
    )) {
      return null;
    }

    final maxScroll = (_geometry.estimatedTotalExtent - viewportHeight)
        .clamp(0.0, double.infinity)
        .toDouble();
    // Offsets grow upwards from the newest message, so aligning the top of
    // a tall message means putting its far end at the viewport's far edge.
    final target = itemExtent > viewportHeight
        ? itemEnd - viewportHeight
        : itemStart - (viewportHeight - itemExtent) / 2;
    return target.clamp(0.0, maxScroll).toDouble();
  }

  bool _isMessageFullyVisible({
    required double itemStart,
    required double itemEnd,
    required double viewportStart,
    required double viewportHeight,
  }) {
    const visibilityTolerance = 1.0;
    final viewportEnd = viewportStart + viewportHeight;
    return itemStart >= viewportStart - visibilityTolerance &&
        itemEnd <= viewportEnd + visibilityTolerance;
  }

  @override
  void initState() {
    super.initState();
    _geometry.addListener(_handleGeometryChanged);
    _MessageAudioTranscriptionRepository.instance.addGlobalListener(
      _handleTranscriptionLayoutChanged,
    );
  }

  @override
  void didUpdateWidget(covariant _MessageList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.timelineGeneration != widget.timelineGeneration) {
      _replyDetailsRequested.clear();
      _replyDetailsFailed.clear();
    }
    if (_itemInputsChanged(oldWidget)) {
      _itemCache.clear();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _itemCache.clear();
  }

  @override
  void dispose() {
    _viewportOffset?.removeListener(_handleViewportOffsetChanged);
    _geometry.removeListener(_handleGeometryChanged);
    _MessageAudioTranscriptionRepository.instance.removeGlobalListener(
      _handleTranscriptionLayoutChanged,
    );
    _geometry.dispose();
    _materializedRevision.dispose();
    jumpHighlight.dispose();
    super.dispose();
  }

  /// Inputs that affect every cached bubble at once. Per-message inputs
  /// (the message itself, grouping, reply target, read receipts) are compared
  /// individually in [_reuseCachedItem].
  bool _itemInputsChanged(_MessageList old) {
    return old.roomId != widget.roomId ||
        old.focusedEventId != widget.focusedEventId ||
        old.interactionRevision != widget.interactionRevision ||
        old.chatFontScale != widget.chatFontScale ||
        old.onOpenUserProfile != widget.onOpenUserProfile ||
        old.onOpenUserProfileByUserId != widget.onOpenUserProfileByUserId ||
        old.onMention != widget.onMention ||
        old.onOpenImage != widget.onOpenImage ||
        old.onReplyToMessage != widget.onReplyToMessage ||
        old.onEditMessage != widget.onEditMessage ||
        old.selection != widget.selection ||
        old.onSelectMessage != widget.onSelectMessage ||
        old.onOpenReplyTarget != widget.onOpenReplyTarget ||
        old.onReplyDetailsNeeded != widget.onReplyDetailsNeeded ||
        old.timelineGeneration != widget.timelineGeneration ||
        old.isReactionTogglePending != widget.isReactionTogglePending ||
        old.onToggleReaction != widget.onToggleReaction ||
        old.onVotePoll != widget.onVotePoll ||
        old.onEndPoll != widget.onEndPoll;
  }

  void _handleTranscriptionLayoutChanged(String transcriptionKey) {
    if (!mounted) {
      return;
    }

    for (final message in widget.messages) {
      final audioSource = message.audioSource;
      if (audioSource == null) {
        continue;
      }

      final key = _MessageAudioRepository.instance.buildKey(
        widget.roomId,
        audioSource,
      );
      if (key != transcriptionKey) {
        continue;
      }

      final messageIndex = widget.messages.indexOf(message);
      if (messageIndex < 0) {
        return;
      }

      final viewportIndex = widget.messages.length - messageIndex + 1;
      _geometry.invalidateMeasuredExtent(viewportIndex);
      _geometry.requestWindowRefresh();
      _scheduleViewportMaintenance();
      _itemCache.remove(ValueKey('history-message-${message.id}'));
      _materializedRevision.value++;
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final showHistoryStatus =
        widget.isLoadingPreviousMessages ||
        !widget.hasMorePreviousMessages ||
        widget.hasPreviousMessagesLoadFailed;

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
          chatFontScale: widget.chatFontScale,
        );
        final messageTextStyles = _MessageTextStyles.fromContext(
          context,
          widget.chatFontScale,
        );
        final itemCount = _itemCount();
        final dataToken = Object.hash(
          widget.extentRevision,
          _readReceiptLayoutFingerprint(),
        );
        final messagesChanged =
            _geometryMessagesRevision != widget.messageRevision;
        final bottomAnchor = messagesChanged ? _captureBottomAnchor() : null;
        _syncStableNewestMessageCount(messagesChanged);
        _geometry.configure(
          itemCount: itemCount,
          resetToken: _extentEstimator.layoutFingerprint,
          dataToken: dataToken,
          estimateToken: Object.hash(
            showHistoryStatus,
            widget.isLoadingPreviousMessages,
            widget.hasPreviousMessagesLoadFailed,
            widget.typingUsers.length,
          ),
          // Bottom padding and typing rows precede the newest message.
          stableItemCount: _stableNewestMessageCount + 2,
          estimateExtent: (index) =>
              _estimateExtentForIndex(index, showHistoryStatus),
          previousIndexOf: _previousViewportIndexOf,
        );
        if (bottomAnchor != null) {
          _keepPositionOnNewerInsertions(bottomAnchor);
        }
        if (messagesChanged || _geometryDataToken != dataToken) {
          _syncGeometryMessagesSnapshot(dataToken);
        }

        return Scrollable(
          controller: widget.scrollController,
          axisDirection: AxisDirection.up,
          physics: _scrollPhysics,
          viewportBuilder: (context, offset) => ListenableBuilder(
            listenable: _materializedRevision,
            builder: (context, _) => _buildViewport(
              context,
              constraints,
              offset,
              showHistoryStatus,
              maxBubbleWidth,
              messageTextStyles,
            ),
          ),
        );
      },
    );
  }

  /// The message at the bottom edge of the viewport and its offset, taken
  /// before the geometry is configured for a changed list.
  _BottomAnchor? _captureBottomAnchor() {
    final previous = _geometryMessagesSnapshot;
    final offset = _viewportOffset;
    if (previous.isEmpty ||
        offset == null ||
        !offset.hasPixels ||
        (widget.focusedEventId == null && offset.pixels <= 0.5)) {
      return null;
    }
    // Viewport indices 0 and 1 are the bottom padding and typing rows.
    final viewportIndex = math.max(_geometry.indexAtOffset(offset.pixels), 2);
    final messageIndex = previous.length - viewportIndex + 1;
    if (messageIndex < 0 || messageIndex >= previous.length) {
      return null;
    }
    return _BottomAnchor(
      messageId: previous[messageIndex].id,
      offset: _geometry.offsetOf(viewportIndex),
    );
  }

  /// Scroll offsets count from the newest message, so messages added below
  /// the viewport push everything else up: at the newest end, or into a gap,
  /// as when a timeline rebuilt after reconnecting loads the messages missed
  /// meanwhile. Unless the viewport follows the newest message (see
  /// [_RenderHistoryViewport.followsNewest]), the offset moves along before
  /// the rows are materialized: the viewport's layout anchor cannot do it, as
  /// the rows it would anchor to are no longer in the window by then. This
  /// also happens when a focused timeline loads a page of newer messages.
  void _keepPositionOnNewerInsertions(_BottomAnchor anchor) {
    final offset = _viewportOffset;
    if (offset == null || !offset.hasPixels) {
      return;
    }
    final messages = widget.messages;
    final messageIndex = messages.lastIndexWhere(
      (message) => message.id == anchor.messageId,
    );
    if (messageIndex < 0) {
      return;
    }
    final viewportIndex = messages.length - messageIndex + 1;
    final correction = _geometry.offsetOf(viewportIndex) - anchor.offset;
    if (correction <= 0.5) {
      return;
    }
    offset.correctBy(correction);
    _geometry.pendingLayoutCorrection += correction;
    _refreshVisibleRange(notify: false);
  }

  void _syncStableNewestMessageCount(bool messagesChanged) {
    final messages = widget.messages;
    if (!messagesChanged) {
      _stableNewestMessageCount = messages.length;
      return;
    }
    final previous = _geometryMessagesSnapshot;
    var stable = 0;
    final limit = math.min(previous.length, messages.length);
    while (stable < limit &&
        identical(
          previous[previous.length - 1 - stable],
          messages[messages.length - 1 - stable],
        )) {
      stable++;
    }
    _stableNewestMessageCount = stable;
  }

  void _syncGeometryMessagesSnapshot(int dataToken) {
    final messages = widget.messages;
    _geometryMessagesSnapshot = List.of(messages, growable: false);
    _geometryMessageIndexById = {
      for (var index = 0; index < messages.length; index++)
        messages[index].id: index,
    };
    _geometryReadReceiptCounts = {
      for (final entry in widget.readReceiptsByMessageId.entries)
        if (entry.value.isNotEmpty) entry.key: entry.value.length,
    };
    _geometryMessagesRevision = widget.messageRevision;
    _geometryDataToken = dataToken;
  }

  /// Maps a viewport index of the current list to the index the same row had
  /// in the list the geometry was last configured with, or `null` when the row
  /// is new or its content changed and must be measured again.
  int? _previousViewportIndexOf(int index) {
    final previousMessages = _geometryMessagesSnapshot;
    if (index == 0 || index == 1) {
      return index;
    }
    if (index == _historyIndex()) {
      return previousMessages.length + 2;
    }
    if (index == _topPaddingIndex()) {
      return previousMessages.length + 3;
    }

    final messageIndex = widget.messages.length - index + 1;
    if (messageIndex < 0 || messageIndex >= widget.messages.length) {
      return null;
    }
    final messages = widget.messages;
    final message = messages[messageIndex];
    final previousMessageIndex = _geometryMessageIndexById[message.id];
    if (previousMessageIndex == null ||
        !identical(previousMessages[previousMessageIndex], message)) {
      return null;
    }
    // Grouping (sender header, bubble tail) depends on the neighbours.
    if (!_sameGroupNeighbour(
          _messageAt(messages, messageIndex - 1),
          _messageAt(previousMessages, previousMessageIndex - 1),
        ) ||
        !_sameGroupNeighbour(
          _messageAt(messages, messageIndex + 1),
          _messageAt(previousMessages, previousMessageIndex + 1),
        )) {
      return null;
    }
    final receiptCount =
        widget.readReceiptsByMessageId[message.id]?.length ?? 0;
    if (receiptCount != (_geometryReadReceiptCounts[message.id] ?? 0)) {
      return null;
    }
    return previousMessages.length - previousMessageIndex + 1;
  }

  static ChatMessage? _messageAt(List<ChatMessage> messages, int index) {
    return index >= 0 && index < messages.length ? messages[index] : null;
  }

  static bool _sameGroupNeighbour(ChatMessage? a, ChatMessage? b) {
    if (a == null || b == null) {
      return a == null && b == null;
    }
    return a.isSystem == b.isSystem && a.senderId == b.senderId;
  }

  /// Only message rows are cached, and none of them depend on the history
  /// status row, so pagination starting or stopping must not evict them.
  void _syncItemCacheFingerprint(
    double maxBubbleWidth,
    _MessageTextStyles messageTextStyles,
  ) {
    final fingerprint = Object.hash(
      maxBubbleWidth,
      messageTextStyles.outgoingBodyStyle,
      messageTextStyles.incomingBodyStyle,
      messageTextStyles.senderStyle,
      messageTextStyles.systemStyle,
    );
    if (_itemCacheFingerprint != fingerprint) {
      _itemCacheFingerprint = fingerprint;
      _itemCache.clear();
    }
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
        _visibleFirstIndex > _visibleLastIndex) {
      _scheduleViewportMaintenance();
    }

    _syncItemCacheFingerprint(maxBubbleWidth, messageTextStyles);
    final children = _materializeChildren(
      showHistoryStatus,
      maxBubbleWidth,
      messageTextStyles,
    );
    final liveKeys = {for (final item in children) item.key!};
    _itemCache.removeWhere((key, _) => !liveKeys.contains(key));
    _mountedItemKeys = liveKeys;

    return _HistoryViewport(
      offset: offset,
      geometry: _geometry,
      cacheExtent: _materializedCacheExtent,
      followsNewest: widget.focusedEventId == null,
      children: children,
    );
  }

  /// Reuses cached items and inflates the rest. Rows that are on screen or
  /// were mounted in the previous build are always inflated, so a row can
  /// never disappear for a frame. Only rows that are both off screen and not
  /// yet mounted (the look-ahead cache) are subject to the
  /// [_maxNewItemsPerFrame] budget, nearest to the viewport first; skipped
  /// rows are picked up on the next frame.
  List<_HistoryViewportItem> _materializeChildren(
    bool showHistoryStatus,
    double maxBubbleWidth,
    _MessageTextStyles messageTextStyles,
  ) {
    if (_materializedFirstIndex > _materializedLastIndex ||
        _geometry.itemCount <= 0) {
      return const [];
    }

    final firstIndex = _materializedFirstIndex.clamp(
      0,
      _geometry.itemCount - 1,
    );
    final lastIndex = _materializedLastIndex.clamp(
      firstIndex,
      _geometry.itemCount - 1,
    );
    final scrollPixels = _effectiveScrollPixels();
    // Padded by half a screen: geometry here still holds estimates for rows
    // that get measured later in this frame, so a row near the edge may end
    // up on screen even if the estimate placed it just outside.
    final onScreenMargin = _viewportHeight / 2;
    final onScreenFirstIndex = _geometry.indexAtOffset(
      scrollPixels - onScreenMargin,
    );
    final onScreenLastIndex = _geometry.indexAtOffset(
      scrollPixels + _viewportHeight + onScreenMargin,
    );

    final reusable = <int, _HistoryViewportItem>{};
    final pendingMetrics = <int, _MessageMetrics?>{};
    final deferrableIndices = <int>[];
    for (var index = firstIndex; index <= lastIndex; index++) {
      final metrics = _messageMetricsForViewportIndex(index);
      final reused = metrics == null
          ? null
          : _reuseCachedItem(index, metrics, showHistoryStatus);
      if (reused != null) {
        reusable[index] = reused;
        continue;
      }
      pendingMetrics[index] = metrics;
      final isOnScreen =
          index >= onScreenFirstIndex && index <= onScreenLastIndex;
      final isMounted = _mountedItemKeys.contains(
        _viewportItemKey(index, showHistoryStatus, metrics?.message),
      );
      if (!isOnScreen && !isMounted) {
        deferrableIndices.add(index);
      }
    }

    final Set<int> deferred;
    if (deferrableIndices.length > _maxNewItemsPerFrame) {
      final viewportCenter = scrollPixels + _viewportHeight / 2;
      double distance(int index) =>
          (_geometry.offsetOf(index) +
                  _geometry.extentOfRange(index, index) / 2 -
                  viewportCenter)
              .abs();
      deferrableIndices.sort((a, b) => distance(a).compareTo(distance(b)));
      deferred = deferrableIndices.skip(_maxNewItemsPerFrame).toSet();
      _scheduleDeferredMaterialization();
    } else {
      deferred = const {};
    }

    final children = <_HistoryViewportItem>[];
    for (var index = firstIndex; index <= lastIndex; index++) {
      if (deferred.contains(index)) {
        continue;
      }
      final reused = reusable[index];
      if (reused != null) {
        children.add(reused);
        continue;
      }
      final metrics = pendingMetrics[index];
      children.add(
        _buildViewportItem(
          index,
          showHistoryStatus,
          maxBubbleWidth,
          messageTextStyles,
          metrics,
        ),
      );
    }
    return children;
  }

  _HistoryViewportItem? _reuseCachedItem(
    int index,
    _MessageMetrics metrics,
    bool showHistoryStatus,
  ) {
    final key = _viewportItemKey(index, showHistoryStatus, metrics.message);
    final cached = _itemCache[key];
    if (cached == null ||
        !cached.matches(
          metrics: metrics,
          repliedToMessage: _repliedToMessage(metrics.message),
          replyDetails: _replyDetails(metrics.message),
          readReceipts:
              widget.readReceiptsByMessageId[metrics.message.id] ?? const [],
        )) {
      return null;
    }
    if (cached.item.index == index) {
      return cached.item;
    }
    // Only the viewport index moved (e.g. a message was appended below):
    // re-wrap the identical child so its subtree is skipped by the framework.
    final rewrapped = _HistoryViewportItem(
      key: key,
      index: index,
      child: cached.item.child,
    );
    _itemCache[key] = _CachedHistoryItem(
      item: rewrapped,
      metrics: cached.metrics,
      repliedToMessage: cached.repliedToMessage,
      replyDetails: cached.replyDetails,
      readReceipts: cached.readReceipts,
    );
    return rewrapped;
  }

  _HistoryViewportItem _buildViewportItem(
    int index,
    bool showHistoryStatus,
    double maxBubbleWidth,
    _MessageTextStyles messageTextStyles,
    _MessageMetrics? metrics,
  ) {
    final item = _HistoryViewportItem(
      key: _viewportItemKey(index, showHistoryStatus, metrics?.message),
      index: index,
      child: _buildItem(
        index,
        showHistoryStatus,
        maxBubbleWidth,
        messageTextStyles,
        metrics,
      ),
    );
    if (metrics != null) {
      _itemCache[item.key!] = _CachedHistoryItem(
        item: item,
        metrics: metrics,
        repliedToMessage: _repliedToMessage(metrics.message),
        replyDetails: _replyDetails(metrics.message),
        readReceipts:
            widget.readReceiptsByMessageId[metrics.message.id] ?? const [],
      );
    }
    return item;
  }

  void _scheduleDeferredMaterialization() {
    if (_deferredMaterializationScheduled) {
      return;
    }
    _deferredMaterializationScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _deferredMaterializationScheduled = false;
      if (mounted) {
        _materializedRevision.value++;
      }
    });
  }

  double get _preloadCacheExtent => _viewportHeight * _preloadedScreensCount;

  double get _materializedCacheExtent =>
      _viewportHeight * _viewportMaterializedCacheScreens;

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
    if (index == _historyIndex()) {
      return const ValueKey('history-pagination');
    }
    if (index == _topPaddingIndex()) {
      return const ValueKey('history-top-padding');
    }
    return ValueKey('history-item-$index');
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
    final rangeUpdate = _refreshVisibleRange(notify: false);
    _preloadVisibleAudioMessages();
    if (rangeUpdate.materializedRangeChanged) {
      _materializedRevision.value++;
    }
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
    final visibleStart = (pixels - _preloadCacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final visibleEnd = pixels + _viewportHeight + _preloadCacheExtent;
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
      updateVisibleRange();
      _materializedRevision.value++;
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

  int _itemCount() {
    return widget.messages.length + 4;
  }

  int _historyIndex() {
    return widget.messages.length + 2;
  }

  int _topPaddingIndex() {
    return _historyIndex() + 1;
  }

  double _estimateExtentForIndex(int index, bool showHistoryStatus) {
    if (index == 0) {
      return _viewportPadding.bottom;
    }

    if (index == 1) {
      return _extentEstimator.typingIndicatorExtent(widget.typingUsers);
    }

    if (index == _historyIndex()) {
      if (!showHistoryStatus) {
        return 0;
      }
      return _extentEstimator.historyPaginationExtent(
        isLoading: widget.isLoadingPreviousMessages,
        hasFailed:
            widget.hasPreviousMessagesLoadFailed &&
            widget.hasMorePreviousMessages,
      );
    }

    if (index == _topPaddingIndex()) {
      return _viewportPadding.top;
    }

    final messageMetrics = _messageMetricsForViewportIndex(index);
    if (messageMetrics == null) {
      return 56;
    }

    final daySeparatorExtent = messageMetrics.daySeparatorLabel == null
        ? 0.0
        : _extentEstimator.daySeparatorExtent;
    if (messageMetrics.message.isSystem) {
      return daySeparatorExtent +
          _extentEstimator.systemMessageExtent(messageMetrics.message);
    }

    return daySeparatorExtent +
        _extentEstimator.messageBubbleExtent(
          roomId: widget.roomId,
          message: messageMetrics.message,
          showSenderName: messageMetrics.isFirstInGroup,
          showAvatar:
              !messageMetrics.message.isMe && messageMetrics.isFirstInGroup,
          hasReadReceipts:
              widget
                  .readReceiptsByMessageId[messageMetrics.message.id]
                  ?.isNotEmpty ??
              false,
          hasThreadSummary:
              widget.onOpenThread != null &&
              messageMetrics.message.threadSummary != null,
        );
  }

  int _readReceiptLayoutFingerprint() {
    return Object.hashAllUnordered(
      widget.readReceiptsByMessageId.entries.map(
        (entry) => Object.hash(entry.key, entry.value.length),
      ),
    );
  }

  Map<String, ChatMessage> _messagesByEventId() {
    if (identical(_replyLookupSource, widget.replyTargets) &&
        _replyLookupRevision == widget.messageRevision) {
      return _replyLookupByEventId;
    }

    final lookup = <String, ChatMessage>{};
    for (final message in widget.replyTargets) {
      final eventId = message.eventId;
      if (eventId != null) {
        lookup[eventId] = message;
      }
    }
    _replyLookupSource = widget.replyTargets;
    _replyLookupRevision = widget.messageRevision;
    _replyLookupByEventId = lookup;
    return lookup;
  }

  ChatMessage? _repliedToMessage(ChatMessage message) {
    final replyToEventId = message.replyToEventId;
    if (replyToEventId == null) {
      return null;
    }
    final repliedToMessage = _messagesByEventId()[replyToEventId];
    if (repliedToMessage == null) {
      _requestReplyDetailsIfMissing(message);
    }
    return repliedToMessage;
  }

  static const _unrequestableReplyDetails = ChatReplyDetails(
    ChatReplyStatus.error,
  );

  ChatReplyDetails? _replyDetails(ChatMessage message) =>
      _replyDetailsFailed.contains(message.eventId)
      ? _unrequestableReplyDetails
      : message.replyDetails;

  /// Only rows being built get here, so only visible replies are fetched.
  void _requestReplyDetailsIfMissing(ChatMessage reply) {
    final eventId = reply.eventId;
    final status = reply.replyDetails?.status;
    if (eventId == null || status == null) {
      return;
    }
    if (status != ChatReplyStatus.unavailable) {
      _replyDetailsRequested.remove(eventId);
      _replyDetailsFailed.remove(eventId);
      return;
    }
    if (!_replyDetailsRequested.add(eventId)) {
      return;
    }
    final generation = widget.timelineGeneration;
    bool isStale() => !mounted || generation != widget.timelineGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (isStale()) {
        return;
      }
      // A timeline that does not hold the reply yet shows it as awaiting the
      // timeline until it does, which asks again.
      widget
          .onReplyDetailsNeeded(eventId)
          .then<void>(
            (_) {},
            onError: (_) {
              if (!isStale()) {
                setState(() => _replyDetailsFailed.add(eventId));
              }
            },
          );
    });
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
        child: _TypingIndicator(
          typingUsers: widget.typingUsers,
          chatFontScale: widget.chatFontScale,
        ),
      );
    }

    if (index == _historyIndex()) {
      if (!showHistoryStatus) {
        return const SizedBox.shrink();
      }
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
        child: _HistoryPaginationIndicator(
          isLoading: widget.isLoadingPreviousMessages,
          hasFailed:
              widget.hasPreviousMessagesLoadFailed &&
              widget.hasMorePreviousMessages,
          onRetry: widget.onRetryPreviousMessages,
          isThread: widget.threadRootEventId != null,
          chatFontScale: widget.chatFontScale,
        ),
      );
    }

    if (index == _topPaddingIndex()) {
      return SizedBox(height: _viewportPadding.top);
    }

    final messageMetrics =
        precomputedMessageMetrics ?? _messageMetricsForViewportIndex(index);
    if (messageMetrics == null) {
      return const SizedBox.shrink();
    }

    final message = messageMetrics.message;
    final repliedToMessage = _repliedToMessage(message);
    final daySeparatorLabel = messageMetrics.daySeparatorLabel;
    final messageRow = message.isSystem
        ? _SystemTimelineEvent(
            message: message,
            textStyle: messageTextStyles.systemStyle,
          )
        : _SelectableMessageRow(
            key: ValueKey('selectable-${message.id}'),
            message: message,
            selection: widget.selection,
            jumpHighlight: jumpHighlight,
            previousRowMessageId: messageMetrics.highlightJoinsPreviousId,
            nextRowMessageId: messageMetrics.highlightJoinsNextId,
            child: _SwipeToReply(
              key: ValueKey('swipe-to-reply-${message.id}'),
              enabled: message.eventId != null,
              onReply: () => widget.onReplyToMessage(message),
              child: _MessageBubble(
                roomId: widget.roomId,
                threadRootEventId: widget.threadRootEventId,
                focusedEventId: widget.focusedEventId,
                message: message,
                maxBubbleWidth: maxBubbleWidth,
                textStyles: messageTextStyles,
                chatFontScale: widget.chatFontScale,
                showSenderName: messageMetrics.isFirstInGroup,
                showAvatar: !message.isMe && messageMetrics.isFirstInGroup,
                isFirstInGroup: messageMetrics.isFirstInGroup,
                isLastInGroup: messageMetrics.isLastInGroup,
                repliedToMessage: repliedToMessage,
                replyDetails: _replyDetails(message),
                readReceipts:
                    widget.readReceiptsByMessageId[message.id] ?? const [],
                onOpenUserProfile: widget.onOpenUserProfile,
                onOpenUserProfileByUserId: widget.onOpenUserProfileByUserId,
                onMention: widget.onMention,
                onOpenImage: widget.onOpenImage,
                onReplyToMessage: widget.onReplyToMessage,
                onEditMessage: widget.onEditMessage,
                onSelectMessage: widget.onSelectMessage,
                onOpenReplyTarget: widget.onOpenReplyTarget,
                isReactionTogglePending: widget.isReactionTogglePending,
                onToggleReaction: widget.onToggleReaction,
                onVotePoll: widget.onVotePoll,
                onEndPoll: widget.onEndPoll,
                onOpenThread: widget.onOpenThread,
                onReplyInThread: widget.onReplyInThread,
              ),
            ),
          );
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
      child: daySeparatorLabel == null
          ? messageRow
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                _DaySeparator(
                  label: daySeparatorLabel,
                  textStyle: messageTextStyles.daySeparatorStyle,
                ),
                messageRow,
              ],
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
    final startsNewDay =
        previousMessage == null ||
        !_isSameLocalDay(previousMessage.timestamp, message.timestamp);
    // A day separator or a system event between two rows sits outside both
    // selection highlights, so it splits them into separate blocks.
    final nextStartsNewDay =
        nextMessage != null &&
        !_isSameLocalDay(message.timestamp, nextMessage.timestamp);

    return _MessageMetrics(
      message: message,
      isFirstInGroup: isFirstInGroup,
      isLastInGroup: isLastInGroup,
      highlightJoinsPreviousId:
          previousMessage == null || previousMessage.isSystem || startsNewDay
          ? null
          : previousMessage.id,
      highlightJoinsNextId:
          nextMessage == null || nextMessage.isSystem || nextStartsNewDay
          ? null
          : nextMessage.id,
      daySeparatorLabel: startsNewDay
          ? formatDaySeparatorLabel(
              message.timestamp,
              DateTime.now(),
              context.l10n,
            )
          : null,
    );
  }

  void _preloadVisibleAudioMessages() {
    if (_visibleFirstIndex > _visibleLastIndex || _geometry.itemCount <= 0) {
      return;
    }

    final repository = _MessageAudioRepository.instance;
    final firstIndex = _visibleFirstIndex.clamp(0, _geometry.itemCount - 1);
    final lastIndex = _visibleLastIndex.clamp(
      firstIndex,
      _geometry.itemCount - 1,
    );
    for (var index = firstIndex; index <= lastIndex; index++) {
      final message = _messageMetricsForViewportIndex(index)?.message;
      if (message == null || !message.hasAudio) {
        continue;
      }
      repository.preload(roomId: widget.roomId, message: message);
    }
  }
}

class _MessageMetrics {
  final ChatMessage message;
  final bool isFirstInGroup;
  final bool isLastInGroup;

  /// Ids of the directly adjacent message rows whose selection highlight can
  /// merge with this one, or null when something else separates them.
  final String? highlightJoinsPreviousId;
  final String? highlightJoinsNextId;

  /// Non-null when this message is the first one of its calendar day.
  final String? daySeparatorLabel;

  const _MessageMetrics({
    required this.message,
    required this.isFirstInGroup,
    required this.isLastInGroup,
    required this.highlightJoinsPreviousId,
    required this.highlightJoinsNextId,
    required this.daySeparatorLabel,
  });
}

bool _isSameLocalDay(DateTime a, DateTime b) {
  final localA = a.toLocal();
  final localB = b.toLocal();
  return localA.year == localB.year &&
      localA.month == localB.month &&
      localA.day == localB.day;
}

/// Formats the calendar day of [timestamp] for a timeline day separator,
/// relative to [now].
String formatDaySeparatorLabel(
  DateTime timestamp,
  DateTime now,
  AppLocalizations l10n,
) {
  final local = timestamp.toLocal();
  final day = DateTime(local.year, local.month, local.day);
  final today = DateTime(now.year, now.month, now.day);
  final daysAgo = today.difference(day).inDays;
  final locale = l10n.localeName;

  if (daysAgo == 0) return l10n.messageListToday;
  if (daysAgo == 1) return l10n.yesterday;
  if (daysAgo > 1 && daysAgo < 7) return DateFormat.EEEE(locale).format(local);
  if (local.year == today.year) {
    return DateFormat.MMMMEEEEd(locale).format(local);
  }
  return DateFormat.yMMMMd(locale).format(local);
}

/// Formats the wall-clock time of [timestamp] for a message bubble footer.
String formatMessageTime(DateTime timestamp) {
  final local = timestamp.toLocal();
  return '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}';
}

String _twoDigits(int value) => value.toString().padLeft(2, '0');

class _BottomAnchor {
  final String messageId;

  /// Of the message's bottom edge, counted from the newest end.
  final double offset;

  const _BottomAnchor({required this.messageId, required this.offset});
}

/// A materialized message row together with the inputs it was built from, so
/// the widget can be reused verbatim while those inputs stay unchanged.
class _CachedHistoryItem {
  final _HistoryViewportItem item;
  final _MessageMetrics metrics;
  final ChatMessage? repliedToMessage;
  final ChatReplyDetails? replyDetails;
  final List<_ReadReceiptUser> readReceipts;

  const _CachedHistoryItem({
    required this.item,
    required this.metrics,
    required this.repliedToMessage,
    required this.replyDetails,
    required this.readReceipts,
  });

  bool matches({
    required _MessageMetrics metrics,
    required ChatMessage? repliedToMessage,
    required ChatReplyDetails? replyDetails,
    required List<_ReadReceiptUser> readReceipts,
  }) {
    return identical(this.metrics.message, metrics.message) &&
        this.metrics.isFirstInGroup == metrics.isFirstInGroup &&
        this.metrics.isLastInGroup == metrics.isLastInGroup &&
        this.metrics.daySeparatorLabel == metrics.daySeparatorLabel &&
        identical(this.repliedToMessage, repliedToMessage) &&
        identical(this.replyDetails, replyDetails) &&
        _sameReadReceipts(this.readReceipts, readReceipts);
  }

  static bool _sameReadReceipts(
    List<_ReadReceiptUser> a,
    List<_ReadReceiptUser> b,
  ) {
    if (identical(a, b)) {
      return true;
    }
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i].userId != b[i].userId ||
          a[i].displayName != b[i].displayName ||
          a[i].avatarUrl != b[i].avatarUrl) {
        return false;
      }
    }
    return true;
  }
}

class _HistoryViewport extends MultiChildRenderObjectWidget {
  final ViewportOffset offset;
  final _HistoryGeometry geometry;
  final double cacheExtent;
  final bool followsNewest;

  const _HistoryViewport({
    required this.offset,
    required this.geometry,
    required this.cacheExtent,
    required this.followsNewest,
    required super.children,
  });

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderHistoryViewport(
      offset: offset,
      geometry: geometry,
      cacheExtent: cacheExtent,
      followsNewest: followsNewest,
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
      ..followsNewest = followsNewest;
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

class _HistoryLayoutAnchor {
  final RenderBox child;
  final double offset;

  const _HistoryLayoutAnchor({required this.child, required this.offset});
}

class _RenderHistoryViewport extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _HistoryViewportParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _HistoryViewportParentData> {
  ViewportOffset _offset;
  _HistoryGeometry _geometry;
  double _cacheExtent;
  double _scrollMin = 0;
  double _scrollMax = 0;
  double? _lastPaintScrollPixels;

  /// While the newest message is shown, a live list keeps showing the newest
  /// as messages arrive. A focused list that paginates forwards keeps the
  /// shown messages in place instead, or loading the next page would skip
  /// the user past it.
  bool followsNewest;

  _RenderHistoryViewport({
    required this._offset,
    required this._geometry,
    required this._cacheExtent,
    required this.followsNewest,
  });

  set offset(ViewportOffset value) {
    if (_offset == value) {
      return;
    }

    _offset.removeListener(_handleOffsetChanged);
    _offset = value;
    _offset.addListener(_handleOffsetChanged);
    _lastPaintScrollPixels = null;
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
    _lastPaintScrollPixels = null;
    markNeedsLayout();
  }

  set cacheExtent(double value) {
    if (_cacheExtent == value) {
      return;
    }

    _cacheExtent = value;
    _lastPaintScrollPixels = null;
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
    final paintScrollPixels = _paintScrollPixels();
    final lastPaintScrollPixels = _lastPaintScrollPixels;
    if (lastPaintScrollPixels != null &&
        (lastPaintScrollPixels - paintScrollPixels).abs() <= 0.01) {
      return;
    }

    _lastPaintScrollPixels = paintScrollPixels;
    markNeedsPaint();
  }

  void _handleGeometryChanged() {
    _lastPaintScrollPixels = null;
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
    final appliedCorrection = _geometry.pendingLayoutCorrection;
    _geometry.pendingLayoutCorrection = 0;
    final anchor = _captureLayoutAnchor(appliedCorrection);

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
    _restoreLayoutAnchor(anchor, appliedCorrection);
    _offset.applyContentDimensions(_scrollMin, _scrollMax);
    _lastPaintScrollPixels = _paintScrollPixels();
    _requestWindowRefreshIfNeeded();
  }

  /// [appliedCorrection] has moved the offset since the children were last
  /// laid out.
  _HistoryLayoutAnchor? _captureLayoutAnchor(double appliedCorrection) {
    if (!_offset.hasPixels ||
        (followsNewest && _offset.pixels <= _scrollMin + 0.5)) {
      return null;
    }

    RenderBox? bestChild;
    double? bestOffset;
    var bestDistance = double.infinity;
    final viewportAnchorY = size.height * 0.35;

    var child = firstChild;
    while (child != null) {
      final parentData = child.parentData! as _HistoryViewportParentData;
      if (!child.hasSize) {
        child = parentData.nextSibling;
        continue;
      }

      final childTop =
          parentData.offset.dy + _offset.pixels - appliedCorrection;
      final childBottom = childTop + child.size.height;
      final distance =
          childTop <= viewportAnchorY && childBottom >= viewportAnchorY
          ? 0.0
          : math.min(
              (childTop - viewportAnchorY).abs(),
              (childBottom - viewportAnchorY).abs(),
            );
      if (distance < bestDistance) {
        bestChild = child;
        bestOffset = parentData.offset.dy;
        bestDistance = distance;
      }
      child = parentData.nextSibling;
    }

    if (bestChild == null || bestOffset == null) {
      return null;
    }

    return _HistoryLayoutAnchor(child: bestChild, offset: bestOffset);
  }

  void _restoreLayoutAnchor(
    _HistoryLayoutAnchor? anchor,
    double appliedCorrection,
  ) {
    if (anchor == null || anchor.child.parent != this || !_offset.hasPixels) {
      return;
    }

    final parentData = anchor.child.parentData! as _HistoryViewportParentData;
    final correction = anchor.offset - parentData.offset.dy - appliedCorrection;
    if (correction.abs() <= 0.5) {
      return;
    }

    final targetPixels = (_offset.pixels + correction)
        .clamp(_scrollMin, _scrollMax)
        .toDouble();
    final clampedCorrection = targetPixels - _offset.pixels;
    if (clampedCorrection.abs() > 0.5) {
      _offset.correctBy(clampedCorrection);
    }
  }

  void _updateScrollBounds() {
    final fullMax = (_geometry.estimatedTotalExtent - size.height).clamp(
      0.0,
      double.infinity,
    );
    _scrollMin = 0;
    _scrollMax = fullMax.toDouble();
  }

  void _requestWindowRefreshIfNeeded() {
    final first = firstChild;
    final last = lastChild;
    if (first == null || last == null) {
      return;
    }

    final firstParentData = first.parentData! as _HistoryViewportParentData;
    final lastParentData = last.parentData! as _HistoryViewportParentData;
    final scrollPixels = _effectiveScrollPixels();
    final desiredStart = (scrollPixels - _cacheExtent)
        .clamp(0, double.infinity)
        .toDouble();
    final desiredEnd = (scrollPixels + size.height + _cacheExtent).clamp(
      0.0,
      _geometry.estimatedTotalExtent,
    );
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
      position: Offset(position.dx, position.dy - _paintScrollPixels()),
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final parentData = child.parentData! as _HistoryViewportParentData;
    transform.translateByDouble(
      parentData.offset.dx,
      parentData.offset.dy + _paintScrollPixels(),
      0,
      1,
    );
  }

  void _paintVisibleChildren(PaintingContext context, Offset offset) {
    final scrollTranslation = Offset(0, _paintScrollPixels());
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

  double _paintScrollPixels() {
    return _offset.pixels;
  }
}

class _HistoryGeometry extends ChangeNotifier {
  /// How far the scroll offset was already moved for changes the viewport's
  /// next layout anchors against, so they are not corrected twice.
  double pendingLayoutCorrection = 0;
  int _itemCount = 0;
  int? _resetToken;
  int? _dataToken;
  int? _estimateToken;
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

  /// [resetToken] changes drop every measurement (the layout itself changed).
  /// [dataToken] changes carry measurements over through [previousIndexOf],
  /// which maps a new viewport index to the index the same row had before, so
  /// rows that did not change keep their exact height instead of flashing
  /// back to an estimate. [stableItemCount] is the number of leading viewport
  /// items whose rows are unchanged when the list grows without either token
  /// changing; measurements beyond it are dropped.
  void configure({
    required int itemCount,
    required int resetToken,
    required int dataToken,
    required int estimateToken,
    required int stableItemCount,
    required double Function(int index) estimateExtent,
    required int? Function(int index) previousIndexOf,
  }) {
    _estimateExtent = estimateExtent;
    if (_resetToken != resetToken) {
      _resetToken = resetToken;
      _dataToken = dataToken;
      _estimateToken = estimateToken;
      _itemCount = itemCount;
      _measuredExtents
        ..clear()
        ..length = itemCount;
      _clearPrefixExtents();
      _scheduleNotification();
      return;
    }

    if (_dataToken != dataToken) {
      _dataToken = dataToken;
      _estimateToken = estimateToken;
      _itemCount = itemCount;
      final previousExtents = List<double?>.of(_measuredExtents);
      _measuredExtents
        ..clear()
        ..length = itemCount;
      for (var index = 0; index < itemCount; index++) {
        final previousIndex = previousIndexOf(index);
        if (previousIndex != null &&
            previousIndex >= 0 &&
            previousIndex < previousExtents.length) {
          _measuredExtents[index] = previousExtents[previousIndex];
        }
      }
      _clearPrefixExtents();
      _scheduleNotification();
      return;
    }

    _itemCount = itemCount;
    if (_estimateToken != estimateToken) {
      _estimateToken = estimateToken;
      _dropEstimatedPrefixExtents();
    }
    if (_measuredExtents.length < itemCount) {
      // On history prepend/insert, indices below the insertion point stay
      // stable but everything above it (older messages, history/top-padding
      // rows) moves upward. Do not reuse their measurements for newly
      // revealed messages.
      final firstUnstableIndex = math.max(
        0,
        math.min(_measuredExtents.length - 2, stableItemCount),
      );
      for (var i = firstUnstableIndex; i < _measuredExtents.length; i++) {
        _measuredExtents[i] = null;
      }
      if (_prefixExtents.length > firstUnstableIndex + 1) {
        _prefixExtents.removeRange(
          firstUnstableIndex + 1,
          _prefixExtents.length,
        );
      }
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

  /// Keeps prefix sums that only depend on measured rows and discards the
  /// rest, so cached estimates from a previous estimator are not reused.
  void _dropEstimatedPrefixExtents() {
    var firstEstimatedIndex = 0;
    while (firstEstimatedIndex < _measuredExtents.length &&
        _measuredExtents[firstEstimatedIndex] != null) {
      firstEstimatedIndex++;
    }
    if (_prefixExtents.length > firstEstimatedIndex + 1) {
      _prefixExtents.removeRange(
        firstEstimatedIndex + 1,
        _prefixExtents.length,
      );
    }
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

  void invalidateMeasuredExtent(int index) {
    if (index < 0 || index >= _itemCount || _measuredExtents[index] == null) {
      return;
    }

    _measuredExtents[index] = null;
    if (index + 1 < _prefixExtents.length) {
      _prefixExtents.removeRange(index + 1, _prefixExtents.length);
    }
    _scheduleNotification();
  }

  void recordMeasuredExtent(int index, double extent, {bool notify = true}) {
    if (index < 0 || index >= _itemCount || extent < 0) {
      return;
    }

    _ensurePrefixThrough(index + 1);
    _measuredExtents[index] = extent;
    // Compare against the extent actually baked into the prefix sums rather
    // than the current estimate: the prefix may still hold an estimate made
    // with an older estimator (e.g. the history row while it was hidden).
    final prefixExtent = _prefixExtents[index + 1] - _prefixExtents[index];
    final delta = extent - prefixExtent;
    if (delta.abs() <= 0.5) {
      return;
    }

    for (var i = index + 1; i < _prefixExtents.length; i++) {
      _prefixExtents[i] += delta;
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
  static const double _audioContentExtent = 48;
  static const double _fileContentExtent = 48;
  static const double _stickerMaxExtent = 180;
  static const double _audioTranscriptionTopPadding = 10;
  static const double _audioTranscriptionDividerExtent = 1;
  static const double _audioTranscriptionLabelGap = 9;
  static const double _audioTranscriptionLabelExtent = 16;
  static const double _audioTranscriptionBodyGap = 6;
  static const double _audioTranscriptionMinWidth = 224;
  static const double _audioTranscriptionMaxWidth = 320;
  static const double _senderBottomPadding = 4;
  static const double _senderMeRightPadding = 12;
  static const double _readReceiptExtent = 24;
  static const double _typingTopMargin = 10;
  static const double _typingMinHeight = 36;
  static const double _historyVerticalPadding = 32;
  static const double _historySpinnerExtent = 20;
  static const double _historyRetryButtonExtent = 32;
  static const double _replyPreviewExtent = 44;
  static const double _replyPreviewBottomGap = 8;

  late TextScaler _textScaler;
  late AppLocalizations _l10n;
  late TextStyle _bodyStyle;
  late TextStyle _incomingBodyStyle;
  late TextStyle _senderStyle;
  late TextStyle _systemStyle;
  late TextStyle _typingStyle;
  late TextStyle _historyStyle;
  late TextStyle _timestampStyle;
  late TextStyle _daySeparatorStyle;
  double contentWidth = 0;
  double maxBubbleWidth = 0;
  int layoutFingerprint = 0;

  void updateContext({
    required BuildContext context,
    required double contentWidth,
    required double maxBubbleWidth,
    required double chatFontScale,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final textScaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.localeOf(context);
    final textDirection = Directionality.of(context);
    final bodyBaseStyle = _scaledChatTextStyle(
      textTheme.bodyMedium ?? const TextStyle(),
      chatFontScale,
    );
    final senderBaseStyle = _scaledChatTextStyle(
      textTheme.labelMedium ?? const TextStyle(),
      chatFontScale,
    );
    final smallBaseStyle = _scaledChatTextStyle(
      textTheme.bodySmall ?? const TextStyle(),
      chatFontScale,
    );

    this.contentWidth = contentWidth;
    this.maxBubbleWidth = maxBubbleWidth;
    _textScaler = textScaler;
    _l10n = context.l10n;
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
    _timestampStyle = _MessageTextStyles.timestampStyleFor(
      textTheme,
      chatFontScale,
    );
    _daySeparatorStyle = _MessageTextStyles.daySeparatorStyleFor(
      textTheme,
      colorScheme,
      chatFontScale,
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
      _styleFingerprint(_timestampStyle),
      _styleFingerprint(_daySeparatorStyle),
    );
  }

  double get daySeparatorExtent {
    final labelHeight = _estimateTextHeight(
      // The longest same-year label: a weekday with a full month name.
      formatDaySeparatorLabel(
        DateTime(2026, 9, 16),
        DateTime(2026, 12, 31),
        _l10n,
      ),
      _daySeparatorStyle,
      maxWidth: contentWidth,
      maxLines: 1,
    );
    return _DaySeparator.verticalPadding +
        _DaySeparator.labelVerticalPadding * 2 +
        labelHeight;
  }

  double typingIndicatorExtent(List<String> typingUsers) {
    final text = _formatTypingText(_l10n, typingUsers);
    final contentHeight = text == null
        ? 0.0
        : _estimateTextHeight(text, _typingStyle, maxWidth: contentWidth);
    return _typingTopMargin +
        (_typingMinHeight > contentHeight + 16
            ? _typingMinHeight
            : contentHeight + 16);
  }

  double historyPaginationExtent({
    required bool isLoading,
    required bool hasFailed,
  }) {
    if (isLoading) {
      return _historyVerticalPadding + _historySpinnerExtent;
    }

    if (hasFailed) {
      return _historyVerticalPadding + _historyRetryButtonExtent;
    }

    return _historyVerticalPadding +
        _estimateTextHeight(
          _l10n.messageListBeginningOfRoom,
          _historyStyle,
          maxWidth: contentWidth,
        );
  }

  double audioTranscriptionExtent({
    required String roomId,
    required ChatMessage message,
    required double bodyMaxWidth,
  }) {
    final audioSource = message.audioSource;
    if (!message.hasAudio || audioSource == null) {
      return 0;
    }

    final key = _MessageAudioRepository.instance.buildKey(roomId, audioSource);
    final snapshot = _MessageAudioTranscriptionRepository.instance.snapshotFor(
      key,
    );
    if (snapshot.status == _AudioTranscriptionStatus.idle) {
      return 0;
    }

    const chromeExtent =
        _audioTranscriptionTopPadding +
        _audioTranscriptionDividerExtent +
        _audioTranscriptionLabelGap +
        _audioTranscriptionLabelExtent +
        _audioTranscriptionBodyGap;
    final transcriptMaxWidth = bodyMaxWidth
        .clamp(_audioTranscriptionMinWidth, _audioTranscriptionMaxWidth)
        .toDouble();
    final text = snapshot.text ?? snapshot.message(_l10n) ?? '';
    final textHeight = _estimateTextHeight(
      text,
      _bodyStyle.copyWith(height: 1.35),
      maxWidth: transcriptMaxWidth,
    );
    return chromeExtent + textHeight;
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
    required String roomId,
    required ChatMessage message,
    required bool showSenderName,
    required bool showAvatar,
    required bool hasReadReceipts,
    required bool hasThreadSummary,
  }) {
    final outerTopSpacing = showSenderName ? 12.0 : 2.0;
    final bodyStyle = _messageBodyStyleForMessage(
      message,
      message.isMe ? _bodyStyle : _incomingBodyStyle,
    );
    final bodyMaxWidth = maxBubbleWidth - _bubbleHorizontalPadding;
    final hasReplyPreview = message.replyToEventId != null;
    final isImageOnly = _HistoryExtentEstimator.isImageOnly(message);
    final imageMaxWidth = isImageOnly ? maxBubbleWidth : bodyMaxWidth;
    final imageSize = imagePreviewSize(message, imageMaxWidth);
    final imageHeight = imageSize.height;
    final audioHeight = message.hasAudio ? _audioContentExtent : 0.0;
    final fileHeight = message.video != null
        ? videoPreviewSize(message, bodyMaxWidth).height
        : message.hasFile
        ? _fileContentExtent
        : 0.0;
    final transcriptionHeight = audioTranscriptionExtent(
      roomId: roomId,
      message: message,
      bodyMaxWidth: bodyMaxWidth,
    );
    final mediaHeight =
        imageHeight + audioHeight + fileHeight + transcriptionHeight;
    final formattedBody = message.formattedBody;
    final tableHeight = formattedBody == null
        ? 0.0
        : _MessageDocumentCache.instance
              .obtain(formattedBody)
              .additionalEstimatedHeight;
    final footerInlinesWithBody = _MessageBubbleFooter.canInlineWithBody(
      message,
    );
    // Mirror the placeholder the body appends for an inline footer as
    // trailing characters, so a wrapped footer counts as an extra line.
    final inlineFooterText = footerInlinesWithBody
        ? _inlineFooterEstimateText(message, bodyStyle)
        : '';
    final textHeight =
        message.isSticker ||
            message.body.isEmpty &&
                (message.hasImage || message.hasAudio || message.hasFile)
        ? 0.0
        : _estimateTextHeight(
                _messageTextForEstimate(message) + inlineFooterText,
                bodyStyle,
                maxWidth: bodyMaxWidth,
              ) +
              tableHeight;
    final mediaTextGap = mediaHeight > 0 && textHeight > 0 ? 8.0 : 0.0;
    final replyPreviewHeight = hasReplyPreview
        ? _replyPreviewExtent + _replyPreviewBottomGap
        : 0.0;
    final verticalPadding = isImageOnly ? 0.0 : _bubbleVerticalPadding;
    // Image-only bubbles overlay the footer on the image instead.
    final footerHeight = isImageOnly || footerInlinesWithBody
        ? 0.0
        : _MessageBubbleFooter.topGap +
              _estimateTextHeight(
                '00:00',
                _timestampStyle,
                maxWidth: bodyMaxWidth,
                maxLines: 1,
              );
    final bubbleHeight =
        replyPreviewHeight +
        mediaHeight +
        mediaTextGap +
        textHeight +
        footerHeight +
        verticalPadding;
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
    final reactionsHeight = _reactionChipsHeight(message);
    final readReceiptHeight = hasReadReceipts ? _readReceiptExtent : 0.0;
    final threadSummaryHeight = hasThreadSummary
        ? _ThreadSummaryCard.topGap + _ThreadSummaryCard.height
        : 0.0;
    final contentHeight =
        senderHeight +
        bubbleHeight +
        reactionsHeight +
        threadSummaryHeight +
        readReceiptHeight;
    return outerTopSpacing +
        (contentHeight > avatarHeight ? contentHeight : avatarHeight);
  }

  double _reactionChipsHeight(ChatMessage message) {
    if (message.reactions.isEmpty) {
      return 0.0;
    }

    final estimatedChipWidth = message.reactions.fold<double>(48, (
      width,
      reaction,
    ) {
      final countWidth = reaction.count > 1
          ? 12.0 + reaction.count.toString().length * 7
          : 0.0;
      final keyWidth = reaction.isImage
          ? 36.0
          : (reaction.key.runes.length * 14.0).clamp(18.0, 96.0).toDouble();
      final chipWidth = 16 + keyWidth + countWidth;
      return chipWidth > width ? chipWidth : width;
    });
    final chipsPerRow = (maxBubbleWidth / estimatedChipWidth).floor().clamp(
      1,
      20,
    );
    final rowCount = (message.reactions.length / chipsPerRow).ceil();
    return 4 + rowCount * 24 + (rowCount - 1) * 4;
  }

  /// Whether the bubble is just the image, with the footer overlaid on it.
  /// A sticker's body is alt text rather than a caption, so it never counts.
  static bool isImageOnly(ChatMessage message) {
    return message.hasImage &&
        (message.body.isEmpty || message.isSticker) &&
        message.replyToEventId == null;
  }

  static const double _videoMaxWidth = 320;
  static const double _videoMaxHeight = 260;

  /// The still frame's size in the bubble, from the size the sender gave
  /// and widescreen without one.
  static Size videoPreviewSize(ChatMessage message, double maxWidth) {
    final video = message.video;
    if (video == null || maxWidth <= 0) {
      return Size.zero;
    }
    final aspectRatio = video.aspectRatio ?? 16 / 9;
    var width = math.min(maxWidth, _videoMaxWidth);
    var height = width / aspectRatio;
    if (height > _videoMaxHeight) {
      height = _videoMaxHeight;
      width = height * aspectRatio;
    }
    return Size(width, height);
  }

  static Size imagePreviewSize(ChatMessage message, double maxWidth) {
    if (!message.hasImage || maxWidth <= 0) {
      return Size.zero;
    }

    final boundedWidth = message.isSticker
        ? math.min(maxWidth, _stickerMaxExtent)
        : maxWidth;
    final width = message.imageWidth;
    final height = message.imageHeight;
    final maxHeight = message.isSticker ? boundedWidth : boundedWidth * 1.25;
    final upperBound = maxHeight < 260.0 ? maxHeight : 260.0;

    if (width == null || height == null || width <= 0 || height <= 0) {
      return Size(boundedWidth, upperBound < 180.0 ? upperBound : 180.0);
    }

    final naturalWidth = width.toDouble();
    final naturalHeight = height.toDouble();
    final scale = <double>[
      1,
      boundedWidth / naturalWidth,
      upperBound / naturalHeight,
    ].reduce((current, next) => next < current ? next : current);

    return Size(naturalWidth * scale, naturalHeight * scale);
  }

  String _inlineFooterEstimateText(ChatMessage message, TextStyle bodyStyle) {
    final footerWidth =
        _MessageBubbleFooter.measureWidth(
          message: message,
          style: _timestampStyle,
          textScaler: _textScaler,
        ) +
        _MessageBubbleFooter.inlineGap;
    final unitWidth = _textScaler.scale(bodyStyle.fontSize ?? 14) * 0.56;
    final units = (footerWidth / unitWidth).ceil();
    return ' ' * units;
  }

  String _messageTextForEstimate(ChatMessage message) {
    final formattedBody = message.formattedBody;
    if (formattedBody == null) {
      return _PlainTextQuoteParser(message.displayBody(_l10n)).parse().text;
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
}

String? _formatTypingText(AppLocalizations l10n, List<String> typingUsers) {
  return switch (typingUsers) {
    [] => null,
    [final name] => l10n.messageListTypingOne(name),
    [final first, final second] => l10n.messageListTypingTwo(first, second),
    [final first, final second, ...final others] => l10n.messageListTypingMany(
      others.length,
      first,
      second,
    ),
  };
}

/// The row above the oldest loaded message: a spinner while paginating, a
/// quiet retry prompt after a failure, or the start-of-history marker.
class _HistoryPaginationIndicator extends StatelessWidget {
  final bool isLoading;
  final bool hasFailed;
  final VoidCallback onRetry;
  final bool isThread;
  final double chatFontScale;

  const _HistoryPaginationIndicator({
    required this.isLoading,
    required this.hasFailed,
    required this.onRetry,
    required this.isThread,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final labelStyle = _scaledChatTextStyleOrNull(
      Theme.of(context).textTheme.bodySmall?.copyWith(
        color: colorScheme.onSurfaceVariant,
        fontWeight: FontWeight.w500,
      ),
      chatFontScale,
    );

    if (hasFailed && !isLoading) {
      return SizedBox(
        height:
            _HistoryExtentEstimator._historyVerticalPadding +
            _HistoryExtentEstimator._historyRetryButtonExtent,
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  '${context.l10n.messageListLoadEarlierFailed} ·',
                  style: labelStyle,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(
                onPressed: onRetry,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 32),
                  textStyle: labelStyle,
                ),
                child: Text(context.l10n.retry),
              ),
            ],
          ),
        ),
      );
    }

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
                isThread
                    ? context.l10n.messageListBeginningOfThread
                    : context.l10n.messageListBeginningOfRoom,
                style: labelStyle,
              ),
      ),
    );
  }
}

@visibleForTesting
Widget historyPaginationIndicatorForTesting({
  required bool isLoading,
  required bool hasFailed,
  required VoidCallback onRetry,
}) {
  return _HistoryPaginationIndicator(
    isLoading: isLoading,
    hasFailed: hasFailed,
    onRetry: onRetry,
    isThread: false,
    chatFontScale: 1,
  );
}

/// Shown in place of the message list when the timeline could not be opened
/// and nothing is cached to fall back on.
class _TimelineUnavailable extends StatelessWidget {
  final VoidCallback onRetry;

  const _TimelineUnavailable({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              context.l10n.chatRoomMessagesUnavailable,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: onRetry, child: Text(context.l10n.retry)),
          ],
        ),
      ),
    );
  }
}

@visibleForTesting
Widget timelineUnavailableForTesting({required VoidCallback onRetry}) {
  return _TimelineUnavailable(onRetry: onRetry);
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
        child: _MessageText(
          text: message.displayBody(context.l10n),
          style: textStyle,
          textAlign: TextAlign.center,
        ),
      ),
    );
  }
}

class _TypingIndicator extends StatelessWidget {
  final List<String> typingUsers;
  final double chatFontScale;

  const _TypingIndicator({
    required this.typingUsers,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final text = _formatTypingText(context.l10n, typingUsers);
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
              style: _scaledChatTextStyleOrNull(
                Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w500,
                ),
                chatFontScale,
              ),
            ),
    );
  }
}

/// Draws a centered day label between two hairlines above the first message
/// of each calendar day.
class _DaySeparator extends StatelessWidget {
  static const double verticalPadding = 24;
  static const double labelVerticalPadding = 4;

  final String label;
  final TextStyle textStyle;

  const _DaySeparator({required this.label, required this.textStyle});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(
        top: verticalPadding - 8,
        bottom: 8,
        left: 8,
        right: 8,
      ),
      child: Center(
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: colorScheme.surfaceContainerHigh,
            shape: const StadiumBorder(),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: labelVerticalPadding,
            ),
            child: Text(label, style: textStyle, maxLines: 1),
          ),
        ),
      ),
    );
  }
}

class _MessageTextStyles {
  final TextStyle outgoingBodyStyle;
  final TextStyle incomingBodyStyle;
  final TextStyle senderStyle;
  final TextStyle systemStyle;
  final TextStyle daySeparatorStyle;

  /// Uncolored base style for bubble footers; the bubble tints it to match
  /// its own foreground.
  final TextStyle timestampStyle;

  const _MessageTextStyles({
    required this.outgoingBodyStyle,
    required this.incomingBodyStyle,
    required this.senderStyle,
    required this.systemStyle,
    required this.daySeparatorStyle,
    required this.timestampStyle,
  });

  static TextStyle timestampStyleFor(
    TextTheme textTheme,
    double chatFontScale,
  ) {
    return _scaledChatTextStyle(
      textTheme.labelSmall ?? const TextStyle(),
      chatFontScale,
    ).copyWith(height: 1.2, letterSpacing: 0);
  }

  static TextStyle daySeparatorStyleFor(
    TextTheme textTheme,
    ColorScheme colorScheme,
    double chatFontScale,
  ) {
    return _scaledChatTextStyle(
      textTheme.labelMedium ?? const TextStyle(),
      chatFontScale,
    ).copyWith(color: colorScheme.onSurfaceVariant, height: 1.2);
  }

  factory _MessageTextStyles.fromContext(
    BuildContext context,
    double chatFontScale,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final bodyBaseStyle = _scaledChatTextStyle(
      textTheme.bodyMedium ?? const TextStyle(),
      chatFontScale,
    );
    final senderBaseStyle = _scaledChatTextStyle(
      textTheme.labelMedium ?? const TextStyle(),
      chatFontScale,
    );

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
      systemStyle:
          _scaledChatTextStyle(
            textTheme.bodySmall ?? const TextStyle(),
            chatFontScale,
          ).copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w500,
            height: 1.35,
            fontStyle: FontStyle.normal,
          ),
      daySeparatorStyle: daySeparatorStyleFor(
        textTheme,
        colorScheme,
        chatFontScale,
      ),
      timestampStyle: timestampStyleFor(textTheme, chatFontScale),
    );
  }
}
