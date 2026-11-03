part of 'chat_room_page.dart';

/// Where a room opens and how far the user has read it.
///
/// A room with unread messages opens at the oldest of them, under a "new
/// messages" divider that stays put for the visit. The `m.fully_read` marker
/// tells where that is: the live timeline's snapshot carries it when loaded,
/// and a focused timeline is loaded around it otherwise. A room without
/// unread messages opens where the user left it in this run, or at the
/// newest message.
///
/// Reading moves the read marker and the read receipt up to the newest
/// message the viewport has shown in full; the room counts as read once that
/// is the newest message there is.
mixin _ChatRoomReadingPosition
    on State<ChatRoomPage>, _ChatRoomComposer, _ChatRoomTimelineView {
  _ReadingStart _readingStart = _ReadingStart.awaitingSnapshot;

  /// The `m.fully_read` event the focused timeline being opened is loaded
  /// around.
  String? _fullyReadFocusEventId;

  String? _unreadDividerMessageId;

  String? _lastReadEventId;
  bool _lastReadReachedLatest = false;

  void _initReadingStart() {
    if (_isThread || widget.initialJumpEventId != null) {
      _readingStart = _ReadingStart.settled;
    }
  }

  @override
  _PendingJump? _readingStartJump() {
    switch (_readingStart) {
      case _ReadingStart.awaitingSnapshot when !_isFocused:
        final marker = _liveTimeline.readMarkerMessageId;
        if (marker != null && _messages.any((m) => m.id == marker)) {
          _unreadDividerMessageId = marker;
          _readingStart = _ReadingStart.placing;
          return _PendingJump.unreadStart(marker);
        }
        _readingStart = _ReadingStart.checkingUnloaded;
        final saved = _ReadingPositions.of(widget.roomId);
        if (saved != null && _messages.any((m) => m.id == saved.messageId)) {
          return _PendingJump.restore(saved);
        }
        return null;
      case _ReadingStart.awaitingFocusedUnread
          when _isFocused &&
              _focusedTimeline?.focusedEventId == _fullyReadFocusEventId:
        final oldestUnread =
            _focusedTimeline?.readMarkerMessageId ?? _messageAfterFullyRead();
        if (oldestUnread == null) {
          _settleReadingStart();
          return null;
        }
        _unreadDividerMessageId = oldestUnread;
        _readingStart = _ReadingStart.placing;
        return _PendingJump.unreadStart(oldestUnread);
      default:
        return null;
    }
  }

  String? _messageAfterFullyRead() {
    final index = _messages.indexWhere(
      (message) => message.eventId == _fullyReadFocusEventId,
    );
    return index >= 0 && index + 1 < _messages.length
        ? _messages[index + 1].id
        : null;
  }

  @override
  void _onLiveTimelineOpened() {
    if (_readingStart == _ReadingStart.checkingUnloaded) {
      unawaited(_openUnloadedUnreadMessages());
    }
  }

  /// Unread messages older than the live timeline loaded are shown in a
  /// focused timeline, a single `/context` request however old they are.
  Future<void> _openUnloadedUnreadMessages() async {
    final roomId = widget.roomId;
    final String? eventId;
    try {
      eventId = await Hub.timelineUnloadedOldestUnreadEvent(roomId);
    } on HubException {
      if (mounted && _readingStart == _ReadingStart.checkingUnloaded) {
        _settleReadingStart();
      }
      return;
    }
    if (!mounted || _readingStart != _ReadingStart.checkingUnloaded) {
      return;
    }
    if (eventId == null) {
      _settleReadingStart();
      return;
    }
    _readingStart = _ReadingStart.awaitingFocusedUnread;
    _fullyReadFocusEventId = eventId;
    final generation = ++_focusRequestGeneration;
    final timeline = widget.timelineFactory(roomId, focusedEventId: eventId);
    final FocusedTimelineOpening opening;
    try {
      opening = await timeline.open();
    } on HubException {
      timeline.dispose();
      if (mounted && _readingStart == _ReadingStart.awaitingFocusedUnread) {
        _settleReadingStart();
      }
      return;
    }
    final isWanted =
        mounted &&
        generation == _focusRequestGeneration &&
        _readingStart == _ReadingStart.awaitingFocusedUnread &&
        opening.threadRootEventId == null;
    if (!isWanted) {
      timeline.dispose();
      if (mounted && _readingStart == _ReadingStart.awaitingFocusedUnread) {
        _settleReadingStart();
      }
      return;
    }
    _showFocusedTimeline(timeline, null);
  }

  @override
  void _onReadingStartPlaced() {
    if (_readingStart == _ReadingStart.placing) {
      _settleReadingStart();
    }
  }

  /// Whatever the user does themselves wins over where the room was about
  /// to open.
  @override
  void _settleReadingStartByUser() {
    if (_readingStart != _ReadingStart.settled) {
      _settleReadingStart();
    }
  }

  void _settleReadingStart() {
    _readingStart = _ReadingStart.settled;
    _fullyReadFocusEventId = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _reportReadingProgress();
      }
    });
  }

  @override
  void _reportReadingProgress() {
    // Only the main timeline counts towards the room's unread state, and
    // its position is the one kept for the room.
    if (_isThread || _readingStart != _ReadingStart.settled || _isLoading) {
      return;
    }
    final list = _messageListKey.currentState;
    if (list == null) {
      return;
    }
    if (!_isFocused) {
      _ReadingPositions.remember(widget.roomId, list.readingPosition);
    }
    var index = list.newestSeenMessageIndex ?? -1;
    while (index >= 0 && _messages[index].eventId == null) {
      index--;
    }
    if (index < 0) {
      return;
    }
    final eventId = _messages[index].eventId!;
    // Local echoes have no event yet; the user's own messages being sent
    // need no reading.
    final reachedLatest =
        !_isFocused &&
        _messages.skip(index + 1).every((message) => message.eventId == null);
    final lastIndex = _lastReadEventId == null
        ? -1
        : _messages.lastIndexWhere(
            (message) => message.eventId == _lastReadEventId,
          );
    if (lastIndex > index ||
        (lastIndex == index && (_lastReadReachedLatest || !reachedLatest))) {
      return;
    }
    _lastReadEventId = eventId;
    _lastReadReachedLatest = reachedLatest;
    unawaited(_sendReadPosition(eventId, reachedLatest: reachedLatest));
  }

  /// A failed receipt for the newest message is resent by the hub once sync
  /// recovers; an older one is overtaken by the next one sent.
  Future<void> _sendReadPosition(
    String eventId, {
    required bool reachedLatest,
  }) async {
    final roomId = widget.roomId;
    try {
      await Hub.markRoomReadUpTo(roomId, eventId, reachedLatest: reachedLatest);
    } on HubException catch (error) {
      if (mounted && roomId == widget.roomId) {
        showHubErrorSnackBar(
          context,
          context.l10n.chatRoomMarkAsReadFailed,
          error,
          kind: ErrorVisibility.background,
        );
      }
    }
  }

  bool _handleReadingScroll(ScrollNotification notification) {
    switch (notification) {
      case UserScrollNotification(direction: != ScrollDirection.idle):
        _settleReadingStartByUser();
      case ScrollEndNotification():
        _reportReadingProgress();
    }
    return false;
  }
}

enum _ReadingStart {
  /// Until the live timeline's first snapshot shows whether its read marker
  /// is loaded.
  awaitingSnapshot,

  /// Asking whether unread messages wait beyond the loaded ones.
  checkingUnloaded,

  /// Loading a focused timeline around the read marker.
  awaitingFocusedUnread,

  /// Scrolling to the oldest unread message.
  placing,

  /// From here on, reading counts.
  settled,
}

/// Where the user left each room in this run, unless at its newest message.
abstract final class _ReadingPositions {
  static final Map<String, _ReadingPosition> _byRoomId = {};

  static _ReadingPosition? of(String roomId) => _byRoomId[roomId];

  static void remember(String roomId, _ReadingPosition? position) {
    if (position == null) {
      _byRoomId.remove(roomId);
    } else {
      _byRoomId[roomId] = position;
    }
  }

  static void clear() => _byRoomId.clear();
}
