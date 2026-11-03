part of 'chat_room_page.dart';

/// Ways around a room's history beyond scrolling: the user's unread
/// mentions one after the other, back to where a jump left off, and to a
/// date.
///
/// Unread mentions are the messages behind the room's unread mention count,
/// which the hub lists from the same events the count comes from; reading
/// them moves the read receipt past them, which drops them from both.
///
/// Every jump away from where the user was reading (a reply quote, a link,
/// a pinned message, a search result, a date) remembers that place, and the
/// jump-to-bottom button leads back to those places one after the other,
/// newest first, before it leads to the newest messages. Going through
/// mentions remembers nothing: the button then leads to the newest
/// messages, past the last mention.
mixin _ChatRoomJumps
    on State<ChatRoomPage>, _ChatRoomComposer, _ChatRoomTimelineView {
  /// Whether the homeserver can find a room's event by date, per session,
  /// once asked; see [clearChatRoomCaches]. Asked on the first jump to a
  /// date rather than up front, as most rooms never jump to one.
  static ({AccountSession session, Future<bool> isSupported})?
  _jumpToDateSupport;
  static ({AccountSession session, bool isSupported})? _knownJumpToDateSupport;

  static bool? get _isJumpToDateSupported {
    final known = _knownJumpToDateSupport;
    return known != null && known.session.isCurrent ? known.isSupported : null;
  }

  final List<_ReturnPoint> _returnPoints = [];

  /// The messages with the room's unread mentions, oldest first, as the hub
  /// last listed them.
  List<String> _unreadMentionEventIds = const [];

  /// Unread mentions already jumped to, which the button skips until the
  /// read receipt drops them from [_unreadMentionEventIds].
  final Set<String> _visitedMentionEventIds = {};

  /// The room's unread mention count, as sync last reported it.
  int _unreadMentionCount = 0;
  int _mentionsRequestGeneration = 0;

  /// Whether a request for the list is running, and whether something that
  /// may change the list happened since it started.
  bool _isListingMentions = false;
  bool _areListedMentionsStale = false;

  bool _canJumpToDate = _isJumpToDateSupported ?? true;

  @override
  bool get _hasReturnPoints => _returnPoints.isNotEmpty;

  List<String> get _pendingMentionEventIds => [
    for (final eventId in _unreadMentionEventIds)
      if (!_visitedMentionEventIds.contains(eventId)) eventId,
  ];

  static void _forgetJumpToDateSupport() {
    _jumpToDateSupport = null;
    _knownJumpToDateSupport = null;
  }

  void _initJumps() {
    if (_isThread) {
      return;
    }
    _unreadMentionCount = widget.unreadMentionsCount;
    _onUnreadMentionsMayHaveChanged();
  }

  /// Sync reported the room again, e.g. as the read receipt moved.
  void _onUnreadMentionCount(int count) {
    _unreadMentionCount = count;
    _onUnreadMentionsMayHaveChanged();
  }

  /// The list follows the room's events and read receipt rather than its
  /// count: the receipt may pass one mention as another arrives, or
  /// decryption may turn one message into a mention as another stops being
  /// one, and the count stays the same.
  @override
  void _onUnreadMentionsMayHaveChanged() {
    if (_isThread) {
      return;
    }
    if (_unreadMentionCount == 0) {
      _mentionsRequestGeneration++;
      _areListedMentionsStale = false;
      if (_unreadMentionEventIds.isNotEmpty) {
        setState(() {
          _unreadMentionEventIds = const [];
          _visitedMentionEventIds.clear();
        });
      }
      return;
    }
    if (_isListingMentions) {
      _areListedMentionsStale = true;
      return;
    }
    unawaited(_listUnreadMentions());
  }

  Future<void> _listUnreadMentions() async {
    final generation = ++_mentionsRequestGeneration;
    _isListingMentions = true;
    _areListedMentionsStale = false;
    List<String>? eventIds;
    try {
      eventIds = await Hub.roomUnreadMentions(widget.roomId);
    } on HubException {
      // The list is asked for again on the room's next change.
    } finally {
      _isListingMentions = false;
    }
    if (!mounted) {
      return;
    }
    if (eventIds != null && generation == _mentionsRequestGeneration) {
      final listed = eventIds;
      setState(() {
        _unreadMentionEventIds = listed;
        _visitedMentionEventIds.retainAll(listed);
      });
    }
    if (_areListedMentionsStale) {
      _onUnreadMentionsMayHaveChanged();
    }
  }

  void _jumpToNextUnreadMention() {
    final eventId = _pendingMentionEventIds.firstOrNull;
    if (eventId == null) {
      return;
    }
    // Only once it shows: one that failed to load stays next.
    _jumpToEvent(
      eventId,
      returnable: false,
      onShown: () {
        if (mounted) {
          setState(() => _visitedMentionEventIds.add(eventId));
        }
      },
    );
  }

  @override
  void _rememberReturnPoint() {
    final point = _currentReturnPoint();
    if (point == null) {
      return;
    }
    _changeReturnPoints(() => _returnPoints.add(point));
  }

  /// Where the viewport is, unless at the newest messages, where the
  /// jump-to-bottom button leads anyway.
  _ReturnPoint? _currentReturnPoint() {
    if (_isLoading || _messages.isEmpty) {
      return null;
    }
    final list = _messageListKey.currentState;
    if (list == null) {
      return null;
    }
    final position = list.readingPosition;
    final ({String messageId, double pixelsAboveRow}) at;
    if (position != null) {
      at = (
        messageId: position.messageId,
        pixelsAboveRow: position.pixelsAboveRow,
      );
    } else if (_isFocused) {
      at = (messageId: _messages.last.id, pixelsAboveRow: 0);
    } else {
      return null;
    }
    final message = _messages.where((m) => m.id == at.messageId).firstOrNull;
    if (message == null) {
      return null;
    }
    return _ReturnPoint(
      messageId: message.id,
      eventId: message.eventId,
      pixelsAboveRow: at.pixelsAboveRow,
    );
  }

  /// Puts the viewport back where the last jump left off: right away when
  /// that message is loaded here or in the live timeline, otherwise in a
  /// focused timeline loaded around it. Returns false when no jump left
  /// anything to go back to.
  @override
  bool _returnToPreviousPoint() {
    if (_returnPoints.isEmpty) {
      return false;
    }
    late final _ReturnPoint point;
    _changeReturnPoints(() => point = _returnPoints.removeLast());
    _settleReadingStartByUser();
    final jump = _PendingJump.returnTo(point);
    if (_messages.any(jump.matches)) {
      _focusRequestGeneration++;
      _scrollToJump(jump);
      return true;
    }
    final eventId = point.eventId;
    final liveMessages = _isFocused ? _liveTimeline.readMessages() : null;
    if (eventId == null ||
        (liveMessages?.any((message) => message.eventId == eventId) ?? false)) {
      _returnToLive(jump: jump);
      return true;
    }
    _focusRequestGeneration++;
    unawaited(_openFocusedTimeline(eventId, jump: jump));
    return true;
  }

  @override
  void _forgetReturnPoints() {
    if (_returnPoints.isEmpty) {
      return;
    }
    _changeReturnPoints(_returnPoints.clear);
  }

  /// The jump-to-bottom button's tooltip says whether it leads back.
  void _changeReturnPoints(void Function() change) {
    setState(change);
    _updateJumpToBottomButtonVisibility();
  }

  /// Reaching the newest messages by scrolling leaves the places jumps left
  /// off behind, as there the button leads nowhere else.
  void _onUserScrollEnded() {
    if (!_isFocused && _isNearBottom) {
      _forgetReturnPoints();
    }
  }

  /// Whether the homeserver can find a room's event by date; when it
  /// cannot, the room's menu drops the entry and says so once.
  ///
  /// The answer belongs to the account that asked: one arriving after that
  /// account signed out says nothing about the next.
  Future<bool> _checkJumpToDateSupport() async {
    if (_isJumpToDateSupported case final isSupported?) {
      return isSupported;
    }
    final session = AccountSession.current;
    final pending = _jumpToDateSupport;
    final probe = pending != null && pending.session.isCurrent
        ? pending
        : (session: session, isSupported: Hub.jumpToDateSupported());
    _jumpToDateSupport = probe;
    final bool isSupported;
    try {
      isSupported = await probe.isSupported;
    } on HubException catch (error) {
      if (identical(_jumpToDateSupport, probe)) {
        _jumpToDateSupport = null;
      }
      if (mounted && session.isCurrent) {
        showHubErrorSnackBar(
          context,
          context.l10n.chatRoomJumpToDateFailed,
          error,
          kind: ErrorVisibility.essential,
        );
      }
      return false;
    }
    if (!session.isCurrent) {
      return false;
    }
    _knownJumpToDateSupport = (session: session, isSupported: isSupported);
    if (!isSupported && mounted) {
      _onJumpToDateUnsupported(session);
    }
    return isSupported;
  }

  void _onJumpToDateUnsupported(AccountSession session) {
    if (!session.isCurrent) {
      return;
    }
    _knownJumpToDateSupport = (session: session, isSupported: false);
    setState(() => _canJumpToDate = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.l10n.chatRoomJumpToDateUnsupported)),
    );
  }

  Future<void> _pickDateToJumpTo() async {
    if (!_canJumpToDate || !await _checkJumpToDateSupport() || !mounted) {
      return;
    }
    final now = DateTime.now();
    final shown =
        _messageListKey.currentState?.readingPosition?.messageId ??
        _messages.lastOrNull?.id;
    final shownDate = _messages
        .where((message) => message.id == shown)
        .firstOrNull
        ?.timestamp
        .toLocal();
    final lastDate = DateTime(now.year, now.month, now.day);
    final picked = await showDatePicker(
      context: context,
      initialDate: shownDate == null || shownDate.isAfter(lastDate)
          ? lastDate
          : shownDate,
      firstDate: DateTime.fromMillisecondsSinceEpoch(0),
      lastDate: lastDate,
      confirmText: context.l10n.chatRoomJumpToDateConfirm,
    );
    if (picked == null || !mounted) {
      return;
    }
    await _jumpToDate(DateTime(picked.year, picked.month, picked.day));
  }

  /// Shows the first message from [day] on, or the newest messages when
  /// none came since.
  Future<void> _jumpToDate(DateTime day) async {
    final session = AccountSession.current;
    _settleReadingStartByUser();
    final returnPoint = _currentReturnPoint();
    void leave(void Function() go) {
      if (returnPoint != null) {
        _changeReturnPoints(() => _returnPoints.add(returnPoint));
      }
      go();
    }

    final generation = ++_focusRequestGeneration;
    final jump = _PendingJump.since(day);
    final firstSince = _messages.indexWhere(jump.matches);
    // The loaded messages cover that time when an older one is loaded too.
    if (firstSince > 0) {
      leave(() => _scrollToJump(jump));
      return;
    }
    if (firstSince < 0 && !_isFocused) {
      leave(_animateToBottom);
      return;
    }
    final String? eventId;
    try {
      eventId = await Hub.roomEventAt(widget.roomId, day);
    } on HubException catch (error) {
      if (!mounted) {
        return;
      }
      if (error.code == HubErrorCode.unsupported) {
        _onJumpToDateUnsupported(session);
        return;
      }
      if (generation == _focusRequestGeneration) {
        showHubErrorSnackBar(
          context,
          context.l10n.chatRoomJumpToDateFailed,
          error,
          kind: ErrorVisibility.essential,
        );
      }
      return;
    }
    if (!mounted || generation != _focusRequestGeneration) {
      return;
    }
    if (eventId == null) {
      leave(
        _isFocused ? () => _returnToLive(isReturnable: true) : _animateToBottom,
      );
      return;
    }
    if (_hasMessageWithEventId(eventId)) {
      leave(() => _scrollToJump(jump));
      return;
    }
    final focusEventId = eventId;
    leave(() => unawaited(_openFocusedTimeline(focusEventId, jump: jump)));
  }
}
