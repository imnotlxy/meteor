part of 'chat_room_page.dart';

/// Shows a chat room's timeline: the live one, or a focused one loaded
/// around a message the user jumped to, and keeps the message list, its
/// scroll position and pagination in step with it.
mixin _ChatRoomTimelineView on State<ChatRoomPage>, _ChatRoomComposer {
  static const double _jumpToBottomButtonViewportThreshold = 1;

  final ScrollController _scrollController = ScrollController();
  final GlobalKey<_MessageListState> _messageListKey =
      GlobalKey<_MessageListState>();

  late ChatTimelineSource _liveTimeline;
  late StreamSubscription<int> _liveTimelineChangesSubscription;
  late StreamSubscription<TimelineLifecycle> _liveTimelineLifecycleSubscription;

  /// Shown instead of [_liveTimeline] after jumping to a message that was not
  /// loaded; the live timeline stays open meanwhile, so going back is instant.
  @override
  ChatTimelineSource? _focusedTimeline;
  StreamSubscription<int>? _focusedTimelineChangesSubscription;

  /// Bumped to drop the result of a focused timeline that is still loading.
  int _focusRequestGeneration = 0;

  /// A focused timeline loaded for a message search result while the search
  /// page is still open, shown once it closes with that result.
  _PreparedFocus? _preparedSearchFocus;

  /// Bumped to drop a focused timeline for a search result that is still
  /// loading once nothing will show it anymore.
  int _searchFocusGeneration = 0;

  SyncState? _lastSyncState;
  PinnedMessages? _pinnedMessages;
  PinnedBannerSelection _pinnedBannerSelection = PinnedBannerSelection.empty;

  /// What the list shows: [_timelineMessages] without the deleted messages
  /// the user chose to hide.
  List<ChatMessage> _messages = [];

  /// Everything the shown timeline holds. Replies and drafts are resolved
  /// against it, so a hidden deleted message still reads as deleted there.
  @override
  List<ChatMessage> _timelineMessages = [];
  bool _showDeletedMessages = true;
  bool _animateMessageDeletion = true;

  final _DissolveCaptures _dissolveCaptures = _DissolveCaptures();

  /// Rows of messages deleted while on screen that are still crumbling away,
  /// by message id. While deleted messages are hidden, these stay in
  /// [_messages] until done.
  Map<String, _MessageDissolve> _dissolvingMessages = const {};

  /// The [_timelineGeneration] the last snapshot came from. A snapshot of
  /// another one replaces messages wholesale, which deletes none of them.
  int? _dissolveBaselineGeneration;

  _PendingJump? _pendingJump;

  bool _isLoading = true;

  bool _hasTimelineOpenFailed = false;
  bool _showJumpToBottomButton = false;
  late final TimelinePaginationController _pagination =
      TimelinePaginationController(
        readViewport: _paginationViewport,
        onPreviousPageFailed: (error) => showHubErrorSnackBar(
          context,
          context.l10n.chatRoomLoadPreviousFailed,
          asHubException(error),
          kind: ErrorVisibility.background,
        ),
        onNewerPageFailed: (error) => showHubErrorSnackBar(
          context,
          context.l10n.chatRoomLoadNewerFailed,
          asHubException(error),
          kind: ErrorVisibility.background,
        ),
        onCaughtUpWithLive: _returnToLive,
      )..addListener(_handlePaginationChanged);

  ChatTimelineSource get _timeline => _focusedTimeline ?? _liveTimeline;
  bool get _isFocused => _focusedTimeline != null;

  int _messageExtentRevision = 0;
  int _messageDataRevision = 0;

  /// Bumped whenever another timeline instance is shown, as what was
  /// requested of the previous one no longer applies.
  int _timelineGeneration = 0;

  MessageSelectionController get _selection;
  _OwnDeletions get _ownDeletions;
  bool get _isThread;
  void focusComposer();
  void _openThread(String rootEventId, {String? jumpToEventId});
  void _continueReplyMoveWith(List<ChatMessage> messages);
  void _continueReplyMoveWithPagination();

  /// After a timeline snapshot changed the shown messages.
  void _onMessagesApplied();

  /// Where the snapshot just applied opens the room, if not at the newest
  /// message; see [_ChatRoomReadingPosition].
  _PendingJump? _readingStartJump();
  void _followUnreadDivider();
  String? get _unreadDividerMessageId;
  void _onLiveTimelineOpened();
  void _onLiveTimelineOpenFailed();
  void _onReadingStartPlaced();
  void _settleReadingStartByUser();
  void _reportReadingProgressUnlessScrolling();
  void _updateNewMessageCount();

  /// Whether a button leads back to where a jump left off, next to the one
  /// to the newest messages; see [_ChatRoomJumps].
  bool get _hasReturnPoints;
  void _rememberReturnPoint();
  void _forgetReturnPoints();
  void _onUnreadMentionsMayHaveChanged();

  Future<void> _openMessageSearch() async {
    final message = await Navigator.of(context).push<ChatMessage>(
      MaterialPageRoute(
        builder: (context) => RoomMessageSearchPage(
          roomId: widget.roomId,
          isRoomEncrypted: (roomId) async =>
              (await Hub.roomDetails(roomId)).isEncrypted,
          loadIndexCoverage: Hub.searchIndexCoverage,
          indexCoverageChanges: HubEvents.searchIndexCoverage,
          prepareResult: _prepareSearchResult,
          discardPreparedResult: _discardPreparedSearchFocus,
        ),
      ),
    );
    final preparedFocus = _preparedSearchFocus;
    _preparedSearchFocus = null;
    _searchFocusGeneration++;
    if (!mounted) {
      preparedFocus?.timeline.dispose();
      return;
    }
    if (message != null) {
      focusComposer();
    }
    final eventId = message?.eventId;
    if (preparedFocus != null && preparedFocus.eventId == eventId) {
      _rememberReturnPoint();
      _focusRequestGeneration++;
      _showOpenedFocusedTimeline(
        preparedFocus.timeline,
        preparedFocus.opening,
        preparedFocus.eventId,
      );
      return;
    }
    preparedFocus?.timeline.dispose();
    if (message == null) {
      return;
    }
    if (eventId != null) {
      _jumpToEvent(eventId);
      return;
    }
    // Search runs over the live timeline, so results without an event id
    // (local echoes) can only be found there.
    _rememberReturnPoint();
    final jump = _PendingJump.message(message.id);
    if (_isFocused) {
      _returnToLive(jump: jump);
    } else {
      _scrollToJump(jump);
    }
  }

  /// Checks a search result while the search page is still open, so one that
  /// cannot be shown is reported there instead of after the page is gone. A
  /// result the live timeline no longer holds, e.g. one deleted since, is
  /// loaded into a focused timeline right away and shown once the page
  /// closes.
  Future<bool> _prepareSearchResult(ChatMessage message) async {
    _discardPreparedSearchFocus();
    final generation = _searchFocusGeneration;
    final eventId = message.eventId;
    final liveMessages = _liveTimeline.readMessages() ?? const <ChatMessage>[];
    if (eventId == null) {
      return liveMessages.any((loaded) => loaded.id == message.id);
    }
    if (_hasMessageWithEventId(eventId) ||
        liveMessages.any((loaded) => loaded.eventId == eventId)) {
      return true;
    }

    final timeline = widget.timelineFactory(
      widget.roomId,
      threadRootEventId: widget.threadRootEventId,
      focusedEventId: eventId,
    );
    final FocusedTimelineOpening opening;
    try {
      opening = await timeline.open();
    } on HubException {
      timeline.dispose();
      return false;
    }
    final loaded = timeline.readMessages();
    final isShown =
        opening.threadRootEventId != null ||
        loaded == null ||
        loaded.any((message) => message.eventId == eventId);
    if (!mounted || generation != _searchFocusGeneration || !isShown) {
      timeline.dispose();
      return false;
    }
    _preparedSearchFocus = _PreparedFocus(eventId, timeline, opening);
    return true;
  }

  void _discardPreparedSearchFocus() {
    _searchFocusGeneration++;
    _preparedSearchFocus?.timeline.dispose();
    _preparedSearchFocus = null;
  }

  /// Shows the message with [eventId] and briefly highlights it.
  ///
  /// A message loaded in the shown timeline, or in the live one behind a
  /// focused timeline, is scrolled to without any request. Any other is
  /// loaded together with its surroundings into a focused timeline: a single
  /// `/context` request however old the message is.
  ///
  /// Unless [returnable] is off, a button then leads back to where the
  /// viewport was. [onShown] follows once the message is
  /// there to see, never when it could not be loaded or another jump came
  /// first.
  void _jumpToEvent(
    String eventId, {
    bool returnable = true,
    VoidCallback? onShown,
  }) {
    if (returnable) {
      _rememberReturnPoint();
    }
    _settleReadingStartByUser();
    _focusRequestGeneration++;
    if (_hasMessageWithEventId(eventId)) {
      _scrollToJump(_PendingJump.event(eventId));
      onShown?.call();
      return;
    }
    if (_timelineMessages.any(
      (message) => message.eventId == eventId && message.isDeleted,
    )) {
      return;
    }
    final liveMessages = _isFocused ? _liveTimeline.readMessages() : null;
    if (liveMessages?.any((message) => message.eventId == eventId) ?? false) {
      _returnToLive(jump: _PendingJump.event(eventId, animate: false));
      onShown?.call();
      return;
    }
    unawaited(_openFocusedTimeline(eventId, onShown: onShown));
  }

  /// Loads a focused timeline around [eventId] and shows [jump] there, or
  /// the event itself; see [_jumpToEvent] for [onShown].
  Future<void> _openFocusedTimeline(
    String eventId, {
    _PendingJump? jump,
    VoidCallback? onShown,
  }) async {
    final generation = _focusRequestGeneration;
    final timeline = widget.timelineFactory(
      widget.roomId,
      threadRootEventId: widget.threadRootEventId,
      focusedEventId: eventId,
    );
    final FocusedTimelineOpening opening;
    try {
      opening = await timeline.open();
    } on HubException {
      timeline.dispose();
      if (mounted && generation == _focusRequestGeneration) {
        // A deliberate tap that did nothing needs an answer, but the cause
        // (offline, no access, deleted) is not actionable here.
        showErrorSnackBar(
          context,
          context.l10n.chatRoomJumpTargetUnavailable,
          kind: ErrorVisibility.essential,
        );
      }
      return;
    }
    if (!mounted || generation != _focusRequestGeneration) {
      timeline.dispose();
      return;
    }
    final loaded = timeline.readMessages();
    final isShown =
        opening.threadRootEventId != null ||
        loaded == null ||
        loaded.any((message) => message.eventId == eventId);
    _showOpenedFocusedTimeline(timeline, opening, eventId, jump: jump);
    if (isShown) {
      onShown?.call();
    }
  }

  /// Shows a focused timeline that has finished opening, or, when its event
  /// turned out to be in a thread, that thread.
  void _showOpenedFocusedTimeline(
    ChatTimelineSource timeline,
    FocusedTimelineOpening opening,
    String eventId, {
    _PendingJump? jump,
  }) {
    if (opening.threadRootEventId case final threadRootEventId?) {
      timeline.dispose();
      _openThread(threadRootEventId, jumpToEventId: eventId);
      return;
    }
    _showFocusedTimeline(
      timeline,
      jump ?? _PendingJump.event(eventId, animate: false),
    );
  }

  void _scrollToJump(_PendingJump jump) {
    _pendingJump = jump;
    _scrollToPendingJump();
  }

  void _scrollToPendingJump() {
    final jump = _pendingJump;
    if (jump == null) {
      return;
    }
    final isReadingStart = jump.restoring != null || jump.isUnreadStart;
    // The divider moves on to the next shown message if its own one gets
    // hidden, e.g. as deleted messages are hidden once settings are read.
    String? targetId() => jump.isUnreadStart
        ? _unreadDividerMessageId
        : _messages.where(jump.matches).firstOrNull?.id;
    if (targetId() == null) {
      if (isReadingStart) {
        _pendingJump = null;
        _onReadingStartPlaced();
      }
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pendingJump != jump) {
        return;
      }

      final list = _messageListKey.currentState;
      final messageId = targetId();
      final restoring = jump.restoring;
      if (isReadingStart) {
        _pendingJump = null;
        final placed = switch (list) {
          _ when list == null || messageId == null => Future.value(false),
          _ when restoring != null => list.restoreReadingPosition(restoring),
          _ => list.revealUnreadStart(messageId),
        };
        unawaited(
          placed.then((_) {
            if (mounted) {
              _onReadingStartPlaced();
            }
          }),
        );
        return;
      }
      if (jump.returnOffset case final pixelsAboveRow?
          when list != null && messageId != null) {
        _pendingJump = null;
        unawaited(
          list.restoreReadingPosition(
            _ReadingPosition(
              messageId: messageId,
              pixelsAboveRow: pixelsAboveRow,
            ),
          ),
        );
        return;
      }
      final didScroll =
          messageId != null &&
          (list?.scrollToMessage(
                messageId,
                animate:
                    jump.animate && !MediaQuery.disableAnimationsOf(context),
              ) ??
              false);
      if (didScroll) {
        _pendingJump = null;
      }
    });
    // A jump that changes nothing else, e.g. from a link, schedules no frame
    // of its own.
    WidgetsBinding.instance.scheduleFrame();
  }

  void _attachTimeline() {
    final timeline = widget.timelineFactory(
      widget.roomId,
      threadRootEventId: widget.threadRootEventId,
    );
    _liveTimeline = timeline;
    _liveTimelineChangesSubscription = timeline.changes.listen((_) {
      if (!mounted) {
        return;
      }
      if (identical(timeline, _timeline)) {
        _refreshMessagesFromSnapshot();
      }
      if (identical(timeline, _liveTimeline)) {
        _onUnreadMentionsMayHaveChanged();
      }
    });
    _liveTimelineLifecycleSubscription = timeline.lifecycle.listen((event) {
      if (mounted && identical(timeline, _timeline)) {
        switch (event) {
          case TimelineReset():
            _onLiveTimelineReset(timeline);
          case TimelineReplaced():
            setState(() => _timelineGeneration++);
          case TimelineHistoryGap():
            _onHistoryGap(event);
        }
      }
    });
    _pagination.reset(timeline, isFocused: false);
    _showMessagesOf(timeline);

    // The pinned banner belongs to the room; a thread view could not jump to
    // most of its messages.
    if (!_isThread) {
      unawaited(_loadPinnedMessages());
    }
    unawaited(
      timeline.open().then(
        (_) {
          if (mounted && identical(timeline, _timeline)) {
            _refreshMessagesFromSnapshot();
          }
          if (mounted && identical(timeline, _liveTimeline)) {
            _onLiveTimelineOpened();
          }
        },
        onError: (Object error) {
          if (mounted && identical(timeline, _liveTimeline)) {
            _onLiveTimelineOpenFailed();
            setState(() => _hasTimelineOpenFailed = true);
            showErrorSnackBar(
              context,
              context.l10n.chatRoomOpenTimelineFailed,
              details: '$error',
              kind: ErrorVisibility.background,
            );
          }
        },
      ),
    );
  }

  /// Swaps the list over to [timeline]'s messages, which have nothing in
  /// common with the ones shown before.
  void _showMessagesOf(
    ChatTimelineSource timeline, {
    bool jumpToBottom = false,
  }) {
    // The old offset means nothing for the new messages, and out of range
    // for a shorter list it would make the list bounce back.
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(_scrollController.position.minScrollExtent);
    }
    _timelineGeneration++;
    _discardDissolves();
    final messages = timeline.readMessages();
    if (messages != null) {
      _applyMessagesSnapshot(messages, jumpToBottom: jumpToBottom);
    } else if (!_isLoading) {
      setState(() {
        _messages = [];
        _timelineMessages = [];
        _messageExtentRevision++;
        _messageDataRevision++;
        _isLoading = true;
      });
    }
  }

  void _showFocusedTimeline(ChatTimelineSource timeline, _PendingJump? jump) {
    _detachFocusedTimeline();
    _focusedTimeline = timeline;
    _focusedTimelineChangesSubscription = timeline.changes.listen((_) {
      if (mounted && identical(timeline, _timeline)) {
        _refreshMessagesFromSnapshot();
      }
    });
    _pagination.reset(timeline, isFocused: true);
    _pendingJump = jump;
    _showMessagesOf(timeline);
    _updateJumpToBottomButtonVisibility();
  }

  /// Drops the focused timeline, if any, and shows the live one again, at
  /// the newest message unless [jump] says where. A focused timeline still
  /// loading is abandoned too.
  ///
  /// Going to the newest messages leaves the places jumps left off behind,
  /// unless it is a jump of its own ([isReturnable]).
  @override
  void _returnToLive({_PendingJump? jump, bool isReturnable = false}) {
    _focusRequestGeneration++;
    if (jump == null && !isReturnable) {
      _forgetReturnPoints();
    }
    if (!_isFocused) {
      if (jump == null && !isReturnable) {
        _jumpToBottom();
      }
      return;
    }
    _detachFocusedTimeline();
    _pagination.reset(_liveTimeline, isFocused: false);
    _pendingJump = jump;
    _showMessagesOf(_liveTimeline, jumpToBottom: jump == null);
    _updateJumpToBottomButtonVisibility();
  }

  void _detachFocusedTimeline({bool keepOpen = false}) {
    _focusedTimelineChangesSubscription?.cancel();
    _focusedTimelineChangesSubscription = null;
    if (!keepOpen) {
      _focusedTimeline?.dispose();
    }
    _focusedTimeline = null;
  }

  /// Rust had to rebuild the live timeline from scratch, so whatever
  /// paginating the previous one learnt about older history no longer holds.
  void _onLiveTimelineReset(ChatTimelineSource timeline) {
    setState(() {
      _pagination.reset(timeline, isFocused: false);
      _timelineGeneration++;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _pagination.loadPreviousMessagesIfNeeded();
      }
    });
  }

  void _onHistoryGap(TimelineHistoryGap gap) {
    _pagination.onHistoryGap(
      filled: gap.filled,
      reachedStart: gap.reachedStart,
    );
  }

  void _reopenTimeline() {
    setState(() => _hasTimelineOpenFailed = false);
    _detachTimeline();
    _attachTimeline();
  }

  void _onSyncStatus(SyncStatus status) {
    final recovered =
        status.state == SyncState.idle && _lastSyncState != SyncState.idle;
    _lastSyncState = status.state;
    if (!recovered || !mounted) {
      return;
    }
    if (_hasTimelineOpenFailed) {
      _reopenTimeline();
    }
    _pagination.onSyncRecovered();
  }

  Future<void> _loadPinnedMessages() async {
    final roomId = widget.roomId;
    try {
      final pinned = await Hub.pinnedMessages(roomId);
      // A live update may already have delivered a newer list.
      if (mounted && roomId == widget.roomId && _pinnedMessages == null) {
        _applyPinnedMessages(pinned);
      }
    } on HubException {
      // The banner appears with the next `pinned_messages` event instead.
    }
  }

  void _applyPinnedMessages(PinnedMessages pinned) {
    setState(() {
      _pinnedMessages = pinned;
      _pinnedBannerSelection = _pinnedBannerSelection.update(
        pinned.newestFirst.map((pinned) => pinned.eventId).toList(),
      );
    });
  }

  void _showNextPinnedMessage() {
    final selection = _pinnedBannerSelection.next();
    setState(() => _pinnedBannerSelection = selection);
    final eventId = selection.selectedEventId;
    if (eventId != null) {
      _jumpToPinnedMessage(eventId);
    }
  }

  void _jumpToPinnedMessage(String eventId) => _jumpToEvent(eventId);

  Future<void> _openPinnedMessages() async {
    final pinned = _pinnedMessages;
    if (pinned == null) {
      return;
    }
    final eventId = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (context) => _PinnedMessagesPage(
          roomId: widget.roomId,
          initialPinnedMessages: pinned,
        ),
      ),
    );
    if (!mounted || eventId == null) {
      return;
    }
    final index = _pinnedBannerSelection.eventIds.indexOf(eventId);
    if (index >= 0) {
      setState(() {
        _pinnedBannerSelection = _pinnedBannerSelection.select(index);
      });
    }
    _jumpToPinnedMessage(eventId);
  }

  /// With [keepShownOpen], something else took over the timeline shown and
  /// disposes it.
  void _detachTimeline({bool keepShownOpen = false}) {
    final keepLiveOpen = keepShownOpen && !_isFocused;
    _focusRequestGeneration++;
    _detachFocusedTimeline(keepOpen: keepShownOpen);
    _liveTimelineChangesSubscription.cancel();
    _liveTimelineLifecycleSubscription.cancel();
    if (!keepLiveOpen) {
      _liveTimeline.dispose();
    }
  }

  void _refreshMessagesFromSnapshot() {
    final messages = _timeline.readMessages();
    if (messages != null) {
      _applyMessagesSnapshot(messages);
    }
  }

  /// Swaps in a freshly pulled snapshot. Because unchanged messages keep their
  /// object identity, the kind of change can be classified cheaply and the
  /// same follow-up behaviour as the old per-diff handlers is preserved.
  void _applyMessagesSnapshot(
    List<ChatMessage> timelineMessages, {
    bool jumpToBottom = false,
  }) {
    final previousTimelineMessages = _timelineMessages;
    _timelineMessages = timelineMessages;
    _startDissolvingDeletedMessages(previousTimelineMessages, timelineMessages);
    final messages = _showDeletedMessages
        ? timelineMessages
        : timelineMessages
              .where(
                (message) =>
                    !message.isDeleted ||
                    _dissolvingMessages.containsKey(message.id),
              )
              .toList();
    final change = _classifyMessageListChange(_messages, messages);
    if (change == _MessageListChange.unchanged && !_isLoading) {
      // Only hidden deleted messages changed, yet replies and the draft may
      // point at them.
      if (!_isSameMessageList(previousTimelineMessages, timelineMessages)) {
        setState(() => _messageDataRevision++);
        _resolveDraftTargetFromTimeline();
      }
      _updateNewMessageCount();
      return;
    }

    // A focused timeline only grows at the bottom by paginating forwards,
    // which must not carry the user along.
    final shouldJumpToBottom =
        jumpToBottom ||
        _isLoading ||
        (!_isFocused && change == _MessageListChange.append && _isNearBottom);
    setState(() {
      _messages = messages;
      _followUnreadDivider();
      _messageDataRevision++;
      // Older insertions keep every newer message in place; the list detects
      // the unchanged suffix itself and keeps its measurements.
      if (change != _MessageListChange.olderInserted) {
        _messageExtentRevision++;
      }
      _isLoading = false;
    });
    final readingStartJump = _readingStartJump();
    if (readingStartJump != null) {
      _pendingJump = readingStartJump;
    }
    _selection.syncWith(messages);
    _continueReplyMoveWith(messages);
    _resolveDraftTargetFromTimeline();
    _onMessagesApplied();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      if (shouldJumpToBottom && readingStartJump == null) {
        _jumpToBottom();
      }
      _scrollToPendingJump();
      _pagination
        ..loadPreviousMessagesIfNeeded()
        ..onFocusedTimelineScroll();
      _reportReadingProgressUnlessScrolling();
    });
  }

  /// Lets every message that turned from shown to deleted since [previous]
  /// crumble away, if its row is on screen. The user's own deletions buzz
  /// once per batch, as soon as one of them is sure to show its particles.
  void _startDissolvingDeletedMessages(
    List<ChatMessage> previous,
    List<ChatMessage> next,
  ) {
    final generation = _timelineGeneration;
    final isSameTimeline = _dissolveBaselineGeneration == generation;
    _dissolveBaselineGeneration = generation;
    if (!isSameTimeline || _isLoading || identical(previous, next)) {
      return;
    }
    Set<String>? shownEventIds;
    final animate =
        _animateMessageDeletion && !MediaQuery.disableAnimationsOf(context);
    final list = _messageListKey.currentState;
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    Map<String, _MessageDissolve>? started;
    final ownDissolves = <_OwnDeletionBatch, List<_MessageDissolve>>{};
    for (final message in next) {
      final eventId = message.eventId;
      if (!message.isDeleted || eventId == null) {
        continue;
      }
      shownEventIds ??= {
        for (final message in previous)
          if (!message.isDeleted && message.eventId != null) message.eventId!,
      };
      if (!shownEventIds.contains(eventId)) {
        continue;
      }
      final ownBatch = _ownDeletions.settle(eventId);
      if (!animate || list == null || !list.isMessageOnScreen(message.id)) {
        continue;
      }
      final dissolve = _dissolveCaptures.capture(
        message.id,
        pixelRatio: pixelRatio,
        leavesNote: _showDeletedMessages,
      );
      if (dissolve == null) {
        continue;
      }
      (started ??= Map.of(_dissolvingMessages))[message.id]?.dispose();
      started[message.id] = dissolve;
      if (dissolve.picture != null && ownBatch != null && !ownBatch.hasBuzzed) {
        (ownDissolves[ownBatch] ??= []).add(dissolve);
      }
    }
    if (started == null) {
      return;
    }
    _dissolvingMessages = started;
    SchedulerBinding.instance
      ..addPostFrameCallback((_) => _settleUnmountedDissolves(generation))
      ..ensureVisualUpdate();
    for (final MapEntry(key: batch, value: dissolves) in ownDissolves.entries) {
      unawaited(_buzzOnceCrumbling(batch, dissolves));
    }
  }

  /// One at a time, as each check reads a picture back.
  Future<void> _buzzOnceCrumbling(
    _OwnDeletionBatch batch,
    List<_MessageDissolve> dissolves,
  ) async {
    for (final dissolve in dissolves) {
      if (batch.hasBuzzed || !await dissolve.rasterizes()) {
        continue;
      }
      if (batch.hasBuzzed || !mounted || dissolve.isDisposed) {
        continue;
      }
      batch.hasBuzzed = true;
      await HapticFeedback.mediumImpact();
      return;
    }
  }

  /// A row pushed out of the built part of the list before its first frame,
  /// e.g. by a burst of new messages, never plays its dissolve, which would
  /// otherwise hold on to its picture and play once scrolled back to.
  void _settleUnmountedDissolves(int generation) {
    if (!mounted || generation != _timelineGeneration) {
      return;
    }
    final unmounted = [
      for (final MapEntry(key: messageId, value: dissolve)
          in _dissolvingMessages.entries)
        if (!dissolve.hasMounted) messageId,
    ];
    for (final messageId in unmounted) {
      _finishDissolving(messageId);
    }
  }

  void _finishDissolving(String messageId) {
    final dissolve = _dissolvingMessages[messageId];
    if (!mounted || dissolve == null) {
      return;
    }
    setState(() {
      _dissolvingMessages = Map.of(_dissolvingMessages)..remove(messageId);
    });
    dissolve.dispose();
    if (!dissolve.leavesNote) {
      _applyMessagesSnapshot(_timelineMessages);
    }
  }

  void _discardDissolves() {
    for (final dissolve in _dissolvingMessages.values) {
      dissolve.dispose();
    }
    _dissolvingMessages = const {};
  }

  static bool _isSameMessageList(
    List<ChatMessage> previous,
    List<ChatMessage> next,
  ) {
    if (previous.length != next.length) {
      return false;
    }
    for (var index = 0; index < next.length; index++) {
      if (!identical(previous[index], next[index])) {
        return false;
      }
    }
    return true;
  }

  static _MessageListChange _classifyMessageListChange(
    List<ChatMessage> previous,
    List<ChatMessage> next,
  ) {
    if (next.length < previous.length) {
      return _MessageListChange.other;
    }

    var retained = 0;
    for (final message in next) {
      if (retained < previous.length &&
          identical(message, previous[retained])) {
        retained++;
      }
    }
    if (retained != previous.length) {
      return _MessageListChange.other;
    }
    if (next.length == previous.length) {
      return _MessageListChange.unchanged;
    }
    if (previous.isNotEmpty && identical(previous.last, next.last)) {
      return _MessageListChange.olderInserted;
    }
    return _MessageListChange.append;
  }

  void _onScroll() {
    _updateJumpToBottomButtonVisibility();
    _pagination.onScroll();
  }

  TimelineViewport? _paginationViewport() {
    if (!_scrollController.hasClients || _isLoading) {
      return null;
    }
    final position = _scrollController.position;
    return TimelineViewport(
      metrics: position,
      messageCount: _messages.length,
      isUserScrolling: position.userScrollDirection != ScrollDirection.idle,
    );
  }

  void _handlePaginationChanged() {
    _continueReplyMoveWithPagination();
    if (mounted) {
      setState(() {});
    }
  }

  Future<bool> _fetchReplyDetails(String replyEventId) =>
      _timeline.fetchReplyDetails(replyEventId);

  bool _hasMessageWithEventId(String eventId) {
    return _messages.any((message) => message.eventId == eventId);
  }

  bool get _isNearBottom {
    if (!_scrollController.hasClients) {
      return true;
    }

    final position = _scrollController.position;
    return position.pixels <= position.minScrollExtent + 80;
  }

  void _updateJumpToBottomButtonVisibility() {
    final shouldShow = _shouldShowJumpToBottomButton;
    if (shouldShow == _showJumpToBottomButton) {
      return;
    }

    setState(() {
      _showJumpToBottomButton = shouldShow;
    });
  }

  /// Always shown on a focused timeline, where it leads back to the latest
  /// messages even from the bottom of the loaded ones, and next to the
  /// button back to where a jump left off.
  bool get _shouldShowJumpToBottomButton {
    if (_isFocused || _hasReturnPoints) {
      return true;
    }
    if (!_scrollController.hasClients || _isLoading) {
      return false;
    }

    final position = _scrollController.position;
    final threshold =
        position.viewportDimension * _jumpToBottomButtonViewportThreshold;
    return position.pixels - position.minScrollExtent > threshold;
  }

  /// Straight to the newest messages, which leaves the places jumps left
  /// off behind.
  void _onJumpToBottomPressed() {
    _abandonJumps();
    if (_isFocused) {
      _returnToLive();
    } else {
      _forgetReturnPoints();
      _animateToBottom();
    }
  }

  /// A jump still under way would otherwise pull the list away again, from
  /// where the user just asked to go instead.
  void _abandonJumps() {
    _settleReadingStartByUser();
    _focusRequestGeneration++;
    _pendingJump = null;
    _messageListKey.currentState?.abandonReveal();
  }

  void _jumpToBottom() {
    if (!_scrollController.hasClients) {
      return;
    }
    _scrollController.jumpTo(_scrollController.position.minScrollExtent);
    if (_showJumpToBottomButton && !_isFocused && !_hasReturnPoints) {
      setState(() {
        _showJumpToBottomButton = false;
      });
    }
  }

  void _animateToBottom() {
    if (!_scrollController.hasClients) {
      return;
    }
    if (MediaQuery.disableAnimationsOf(context)) {
      _jumpToBottom();
      return;
    }

    unawaited(
      _scrollController.animateTo(
        _scrollController.position.minScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ),
    );
  }
}

/// How a freshly pulled message snapshot differs from the displayed list.
enum _MessageListChange { unchanged, append, olderInserted, other }
