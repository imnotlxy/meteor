part of 'chat_room_page.dart';

class _MessageList extends StatefulWidget {
  final String roomId;
  final List<ChatMessage> messages;
  final int extentRevision;
  final int messageRevision;
  final Map<String, List<_ReadReceiptUser>> readReceiptsByMessageId;
  final List<String> typingUsers;
  final ScrollController scrollController;
  final bool isLoadingPreviousMessages;
  final bool hasMorePreviousMessages;
  final double chatFontScale;
  final ValueChanged<ChatMessage> onOpenUserProfile;
  final ValueChanged<String> onOpenUserProfileByUserId;
  final ValueChanged<ChatMessage> onMention;
  final ValueChanged<ChatMessage> onOpenImage;
  final ValueChanged<ChatMessage> onReplyToMessage;
  final ValueChanged<ChatMessage> onEditMessage;
  final ValueChanged<String> onOpenReplyTarget;
  final ValueChanged<Set<String>> onMissingReplyReferences;
  final bool Function(String eventId, String key) isReactionTogglePending;
  final void Function(String eventId, String key) onToggleReaction;
  final void Function(String pollEventId, String answerId) onVotePoll;
  final ValueChanged<String> onEndPoll;

  const _MessageList({
    super.key,
    required this.roomId,
    required this.messages,
    required this.extentRevision,
    required this.messageRevision,
    required this.readReceiptsByMessageId,
    required this.typingUsers,
    required this.scrollController,
    required this.isLoadingPreviousMessages,
    required this.hasMorePreviousMessages,
    required this.chatFontScale,
    required this.onOpenUserProfile,
    required this.onOpenUserProfileByUserId,
    required this.onMention,
    required this.onOpenImage,
    required this.onReplyToMessage,
    required this.onEditMessage,
    required this.onOpenReplyTarget,
    required this.onMissingReplyReferences,
    required this.isReactionTogglePending,
    required this.onToggleReaction,
    required this.onVotePoll,
    required this.onEndPoll,
  });

  @override
  State<_MessageList> createState() => _MessageListState();
}

class _MessageListState extends State<_MessageList> {
  static const int _preloadedScreensCount = 4;
  static const double _viewportMaterializedCacheScreens = 1;
  static const Duration _textWarmupFrameBudget = Duration(milliseconds: 4);
  static const EdgeInsets _viewportPadding = EdgeInsets.fromLTRB(12, 8, 12, 12);
  static const ScrollPhysics _scrollPhysics = BouncingScrollPhysics(
    parent: AlwaysScrollableScrollPhysics(),
  );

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
  List<ChatMessage>? _replyLookupSource;
  int? _replyLookupRevision;
  Map<String, ChatMessage> _replyLookupByEventId = const {};
  Set<String> _lastReportedMissingReplyEventIds = const {};

  bool scrollToMessageWithEventId(String eventId, {bool tracePath = false}) {
    final message = _messagesByEventId()[eventId];
    if (message == null) {
      return false;
    }
    return scrollToMessage(message.id, tracePath: tracePath);
  }

  bool scrollToMessage(String messageId, {bool tracePath = false}) {
    final messageIndex = widget.messages.indexWhere(
      (message) => message.id == messageId,
    );
    if (messageIndex < 0 ||
        !widget.scrollController.hasClients ||
        _geometry.itemCount <= 0) {
      return false;
    }

    final viewportIndex = widget.messages.length - messageIndex + 1;
    final viewportHeight = _viewportHeight > 0
        ? _viewportHeight
        : widget.scrollController.position.viewportDimension;
    final itemStart = _geometry.offsetOf(viewportIndex);
    final itemEnd = _geometry.offsetOf(viewportIndex + 1);
    final itemExtent = itemEnd - itemStart;
    final maxScroll = (_geometry.estimatedTotalExtent - viewportHeight)
        .clamp(0.0, double.infinity)
        .toDouble();
    final currentPixels = widget.scrollController.position.pixels;
    if (_isMessageFullyVisible(
      itemStart: itemStart,
      itemEnd: itemEnd,
      viewportStart: currentPixels,
      viewportHeight: viewportHeight,
    )) {
      return true;
    }

    final target = (itemStart - (viewportHeight - itemExtent) / 2)
        .clamp(0.0, maxScroll)
        .toDouble();

    _geometry.requestWindowRefresh();
    _scheduleViewportMaintenance();
    final distance = (target - currentPixels).abs();
    unawaited(
      widget.scrollController.animateTo(
        target,
        duration: tracePath
            ? _traceScrollDuration(distance, viewportHeight)
            : const Duration(milliseconds: 220),
        curve: tracePath ? Curves.easeInOutCubic : Curves.easeOutCubic,
      ),
    );
    return true;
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

  Duration _traceScrollDuration(double distance, double viewportHeight) {
    if (distance <= 1 || viewportHeight <= 0) {
      return const Duration(milliseconds: 220);
    }

    final screenCount = distance / viewportHeight;
    final milliseconds = (280 + screenCount * 190).clamp(360, 1800).round();
    return Duration(milliseconds: milliseconds);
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
  void dispose() {
    _viewportOffset?.removeListener(_handleViewportOffsetChanged);
    _geometry.removeListener(_handleGeometryChanged);
    _MessageAudioTranscriptionRepository.instance.removeGlobalListener(
      _handleTranscriptionLayoutChanged,
    );
    _geometry.dispose();
    super.dispose();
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
      setState(() {});
      return;
    }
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
          chatFontScale: widget.chatFontScale,
        );
        final messageTextStyles = _MessageTextStyles.fromContext(
          context,
          widget.chatFontScale,
        );
        final itemCount = _itemCount();
        _geometry.configure(
          itemCount: itemCount,
          resetToken: Object.hash(
            widget.extentRevision,
            _extentEstimator.layoutFingerprint,
            _readReceiptLayoutFingerprint(),
          ),
          estimateToken: Object.hash(
            showHistoryStatus,
            widget.isLoadingPreviousMessages,
            widget.typingUsers.length,
          ),
          estimateExtent: (index) =>
              _estimateExtentForIndex(index, showHistoryStatus),
        );

        return Scrollable(
          controller: widget.scrollController,
          axisDirection: AxisDirection.up,
          physics: _scrollPhysics,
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
    if (index == _historyIndex()) {
      return const ValueKey('history-pagination');
    }
    if (index == _topPaddingIndex()) {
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
        hasReadReceipts:
            widget.readReceiptsByMessageId[message.id]?.isNotEmpty ?? false,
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
    _preloadPreparedAudioMessages();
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
    required bool hasReadReceipts,
  }) {
    final outerTopSpacing = showSenderName ? 12.0 : 2.0;
    final formattedBody = message.formattedBody;
    final tableEstimate = formattedBody == null
        ? 0.0
        : _MessageDocumentCache.instance
              .obtain(formattedBody)
              .additionalEstimatedHeight;
    final bodyHeight = (bodyLayout?.height ?? 0) + tableEstimate;
    final hasReplyPreview = message.replyToEventId != null;
    final isImageOnly =
        message.hasImage && message.body.isEmpty && !hasReplyPreview;
    final imageMaxWidth = isImageOnly ? bubbleMaxWidth : bodyMaxWidth;
    final imageSize = _HistoryExtentEstimator.imagePreviewSize(
      message,
      imageMaxWidth,
    );
    final imageHeight = imageSize.height;
    final audioHeight = message.hasAudio
        ? _HistoryExtentEstimator._audioContentExtent
        : 0.0;
    final fileHeight = message.hasFile
        ? _HistoryExtentEstimator._fileContentExtent
        : 0.0;
    final transcriptionHeight = message.hasAudio
        ? _extentEstimator.audioTranscriptionExtent(
            roomId: widget.roomId,
            message: message,
            bodyMaxWidth: bodyMaxWidth,
          )
        : 0.0;
    final mediaHeight =
        imageHeight + audioHeight + fileHeight + transcriptionHeight;
    final mediaTextGap = mediaHeight > 0 && bodyHeight > 0 ? 8.0 : 0.0;
    final replyPreviewHeight = hasReplyPreview
        ? _HistoryExtentEstimator._replyPreviewExtent +
              _HistoryExtentEstimator._replyPreviewBottomGap
        : 0.0;
    final verticalPadding = isImageOnly
        ? 0.0
        : _HistoryExtentEstimator._bubbleVerticalPadding;
    final bubbleHeight =
        replyPreviewHeight +
        mediaHeight +
        mediaTextGap +
        bodyHeight +
        verticalPadding;
    final senderHeight = showSenderName
        ? (senderLayout?.height ?? 0) +
              _HistoryExtentEstimator._senderBottomPadding
        : 0.0;
    final avatarHeight = showAvatar ? 30.0 : 0.0;
    final readReceiptHeight = hasReadReceipts
        ? _HistoryExtentEstimator._readReceiptExtent
        : 0.0;
    final contentHeight = senderHeight + bubbleHeight + readReceiptHeight;
    return outerTopSpacing +
        (contentHeight > avatarHeight ? contentHeight : avatarHeight);
  }

  bool _shouldLayoutMessageBody(ChatMessage message) {
    return message.body.isNotEmpty ||
        message.formattedBody != null ||
        (!message.hasImage && !message.hasAudio && !message.hasFile);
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
      );
    }

    if (index == _topPaddingIndex()) {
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
      roomId: widget.roomId,
      message: messageMetrics.message,
      showSenderName: messageMetrics.isFirstInGroup,
      showAvatar: !messageMetrics.message.isMe && messageMetrics.isFirstInGroup,
      hasReadReceipts:
          widget
              .readReceiptsByMessageId[messageMetrics.message.id]
              ?.isNotEmpty ??
          false,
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
    if (identical(_replyLookupSource, widget.messages) &&
        _replyLookupRevision == widget.messageRevision) {
      return _replyLookupByEventId;
    }

    final lookup = <String, ChatMessage>{};
    for (final message in widget.messages) {
      final eventId = message.eventId;
      if (eventId != null) {
        lookup[eventId] = message;
      }
    }
    _replyLookupSource = widget.messages;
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
      _reportMissingReplyReference(replyToEventId);
    }
    return repliedToMessage;
  }

  void _reportMissingReplyReference(String eventId) {
    if (_lastReportedMissingReplyEventIds.contains(eventId)) {
      return;
    }

    _lastReportedMissingReplyEventIds = {
      ..._lastReportedMissingReplyEventIds,
      eventId,
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        widget.onMissingReplyReferences({eventId});
      }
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
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
      child: message.isSystem
          ? _SystemTimelineEvent(
              message: message,
              textStyle: messageTextStyles.systemStyle,
            )
          : _SwipeToReply(
              key: ValueKey('swipe-to-reply-${message.id}'),
              enabled: message.eventId != null,
              onReply: () => widget.onReplyToMessage(message),
              child: _MessageBubble(
                roomId: widget.roomId,
                message: message,
                maxBubbleWidth: maxBubbleWidth,
                textStyles: messageTextStyles,
                chatFontScale: widget.chatFontScale,
                showSenderName: messageMetrics.isFirstInGroup,
                showAvatar: !message.isMe && messageMetrics.isFirstInGroup,
                isFirstInGroup: messageMetrics.isFirstInGroup,
                isLastInGroup: messageMetrics.isLastInGroup,
                repliedToMessage: repliedToMessage,
                readReceipts:
                    widget.readReceiptsByMessageId[message.id] ?? const [],
                onOpenUserProfile: widget.onOpenUserProfile,
                onOpenUserProfileByUserId: widget.onOpenUserProfileByUserId,
                onMention: widget.onMention,
                onOpenImage: widget.onOpenImage,
                onReplyToMessage: widget.onReplyToMessage,
                onEditMessage: widget.onEditMessage,
                onOpenReplyTarget: widget.onOpenReplyTarget,
                isReactionTogglePending: widget.isReactionTogglePending,
                onToggleReaction: widget.onToggleReaction,
                onVotePoll: widget.onVotePoll,
                onEndPoll: widget.onEndPoll,
              ),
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

  void _preloadPreparedAudioMessages() {
    if (_preparedFirstIndex > _preparedLastIndex) {
      return;
    }

    final repository = _MessageAudioRepository.instance;
    final firstIndex = _preparedFirstIndex.clamp(0, _geometry.itemCount - 1);
    final lastIndex = _preparedLastIndex.clamp(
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
  int _preparedFirstIndex;
  int _preparedLastIndex;
  double _scrollMin = 0;
  double _scrollMax = 0;
  double _preparedStartOffset = 0;
  double _preparedEndOffset = 0;
  double? _lastPaintScrollPixels;

  _RenderHistoryViewport({
    required this._offset,
    required this._geometry,
    required this._cacheExtent,
    required this._preparedFirstIndex,
    required this._preparedLastIndex,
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

  set preparedRange((int, int) value) {
    if (_preparedFirstIndex == value.$1 && _preparedLastIndex == value.$2) {
      return;
    }

    _preparedFirstIndex = value.$1;
    _preparedLastIndex = value.$2;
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
    final anchor = _captureLayoutAnchor();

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
    _restoreLayoutAnchor(anchor);
    _offset.applyContentDimensions(_scrollMin, _scrollMax);
    _lastPaintScrollPixels = _paintScrollPixels();
    _requestWindowRefreshIfNeeded();
  }

  _HistoryLayoutAnchor? _captureLayoutAnchor() {
    if (!_offset.hasPixels || _offset.pixels <= _scrollMin + 0.5) {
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

      final childTop = parentData.offset.dy + _offset.pixels;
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

  void _restoreLayoutAnchor(_HistoryLayoutAnchor? anchor) {
    if (anchor == null || anchor.child.parent != this || !_offset.hasPixels) {
      return;
    }

    final parentData = anchor.child.parentData! as _HistoryViewportParentData;
    final correction = anchor.offset - parentData.offset.dy;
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
  int _itemCount = 0;
  int? _resetToken;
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

  void configure({
    required int itemCount,
    required int resetToken,
    required int estimateToken,
    required double Function(int index) estimateExtent,
  }) {
    _estimateExtent = estimateExtent;
    if (_resetToken != resetToken) {
      _resetToken = resetToken;
      _estimateToken = estimateToken;
      _itemCount = itemCount;
      _measuredExtents
        ..clear()
        ..length = itemCount;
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
      final firstUnstableIndex = _measuredExtents.length > 2
          ? _measuredExtents.length - 2
          : 0;
      // On history prepend, old message indices stay stable but the
      // history/top-padding rows move upward. Do not reuse their measurements
      // for newly revealed messages.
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
  static const double _replyPreviewExtent = 44;
  static const double _replyPreviewBottomGap = 8;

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
    final text = snapshot.text ?? snapshot.message ?? '';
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
  }) {
    final outerTopSpacing = showSenderName ? 12.0 : 2.0;
    final bodyStyle = _messageBodyStyleForMessage(
      message,
      message.isMe ? _bodyStyle : _incomingBodyStyle,
    );
    final bodyMaxWidth = maxBubbleWidth - _bubbleHorizontalPadding;
    final hasReplyPreview = message.replyToEventId != null;
    final isImageOnly =
        message.hasImage && message.body.isEmpty && !hasReplyPreview;
    final imageMaxWidth = isImageOnly ? maxBubbleWidth : bodyMaxWidth;
    final imageSize = imagePreviewSize(message, imageMaxWidth);
    final imageHeight = imageSize.height;
    final audioHeight = message.hasAudio ? _audioContentExtent : 0.0;
    final fileHeight = message.hasFile ? _fileContentExtent : 0.0;
    final transcriptionHeight = audioTranscriptionExtent(
      roomId: roomId,
      message: message,
      bodyMaxWidth: bodyMaxWidth,
    );
    final mediaHeight =
        imageHeight + audioHeight + fileHeight + transcriptionHeight;
    final textHeight =
        message.body.isEmpty &&
            (message.hasImage || message.hasAudio || message.hasFile)
        ? 0.0
        : _estimateTextHeight(
            _messageTextForEstimate(message),
            bodyStyle,
            maxWidth: bodyMaxWidth,
          );
    final mediaTextGap = mediaHeight > 0 && textHeight > 0 ? 8.0 : 0.0;
    final replyPreviewHeight = hasReplyPreview
        ? _replyPreviewExtent + _replyPreviewBottomGap
        : 0.0;
    final verticalPadding = isImageOnly ? 0.0 : _bubbleVerticalPadding;
    final bubbleHeight =
        replyPreviewHeight +
        mediaHeight +
        mediaTextGap +
        textHeight +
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
    final contentHeight =
        senderHeight + bubbleHeight + reactionsHeight + readReceiptHeight;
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
      final keyWidth = (reaction.key.runes.length * 14.0)
          .clamp(18.0, 96.0)
          .toDouble();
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
  final double chatFontScale;

  const _HistoryPaginationIndicator({
    required this.isLoading,
    required this.chatFontScale,
  });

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
                style: _scaledChatTextStyleOrNull(
                  Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                  chatFontScale,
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
  final double chatFontScale;

  const _TypingIndicator({
    required this.typingUsers,
    required this.chatFontScale,
  });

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
    );
  }
}
