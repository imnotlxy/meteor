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
/// message the viewport has shown in full, once scrolling stops; the room
/// counts as read once that is the newest message there is.
mixin _ChatRoomReadingPosition
    on State<ChatRoomPage>, _ChatRoomComposer, _ChatRoomTimelineView {
  _ReadingStart _readingStart = _ReadingStart.awaitingSnapshot;

  /// The event the focused timeline being opened for the unread messages is
  /// loaded around.
  String? _unreadFocusEventId;

  /// The oldest unread message as the hub placed it when the room opened,
  /// which may since have been deleted and hidden.
  String? _unreadStartMessageId;

  /// The message the divider shows above: the first shown one from
  /// [_unreadStartMessageId] on.
  @override
  String? _unreadDividerMessageId;

  /// What the hub confirmed, and what it is sending: only a confirmed report
  /// is not sent again.
  _ReadReport? _confirmedRead;
  _ReadReport? _sendingRead;

  void _initReadingStart() {
    if (_isThread || widget.initialJumpEventId != null) {
      _readingStart = _ReadingStart.settled;
    }
  }

  /// Until the room is placed where it opens, its list is laid out but not
  /// shown, so it does not show the newest messages first.
  bool get _hidesMessagesUntilPlaced => _readingStart != _ReadingStart.settled;

  @override
  void _followUnreadDivider() {
    _unreadDividerMessageId = _shownUnreadStart(_unreadStartMessageId);
  }

  @override
  _PendingJump? _readingStartJump() {
    switch (_readingStart) {
      case _ReadingStart.awaitingSnapshot when !_isFocused:
        final start = _startUnreadAt(_liveTimeline.readMarkerMessageId);
        if (start != null) {
          return start;
        }
        _readingStart = _ReadingStart.checkingUnloaded;
        final saved = _ReadingPositions.of(widget.roomId);
        if (saved != null && _messages.any((m) => m.id == saved.messageId)) {
          return _PendingJump.restore(saved);
        }
        return null;
      case _ReadingStart.awaitingFocusedUnread
          when _isFocused &&
              _focusedTimeline?.focusedEventId == _unreadFocusEventId:
        final start = _startUnreadAt(_focusedTimeline?.readMarkerMessageId);
        if (start == null) {
          _settleReadingStart();
        }
        return start;
      default:
        return null;
    }
  }

  _PendingJump? _startUnreadAt(String? oldestUnreadMessageId) {
    final shown = _shownUnreadStart(oldestUnreadMessageId);
    if (shown == null) {
      return null;
    }
    _unreadStartMessageId = oldestUnreadMessageId;
    _unreadDividerMessageId = shown;
    _readingStart = _ReadingStart.placing;
    return _PendingJump.unreadStart(shown);
  }

  /// The first message from [oldestUnreadMessageId] on that the list shows
  /// and someone else sent, as the hub's choice may be a deleted message the
  /// user hides.
  String? _shownUnreadStart(String? oldestUnreadMessageId) {
    if (oldestUnreadMessageId == null) {
      return null;
    }
    final start = _timelineMessages.indexWhere(
      (message) => message.id == oldestUnreadMessageId,
    );
    if (start < 0) {
      return null;
    }
    final shownIds = {for (final message in _messages) message.id};
    for (final message in _timelineMessages.skip(start)) {
      if (shownIds.contains(message.id) && !message.isMe) {
        return message.id;
      }
    }
    return null;
  }

  @override
  void _onLiveTimelineOpened() {
    if (_readingStart == _ReadingStart.checkingUnloaded) {
      unawaited(_openUnloadedUnreadMessages());
    }
  }

  @override
  void _onLiveTimelineOpenFailed() {
    if (_readingStart != _ReadingStart.settled) {
      _settleReadingStart();
    }
  }

  /// Unread messages older than the live timeline loaded are shown in a
  /// focused timeline, which the hub tells where to load.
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
    _unreadFocusEventId = eventId;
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

  /// Whether or not the list got there, e.g. when the message went away
  /// meanwhile. A restored position waits for the hub to tell whether
  /// unread messages wait beyond the loaded ones.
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
    setState(() {
      _readingStart = _ReadingStart.settled;
      _unreadFocusEventId = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _reportReadingProgress();
      }
    });
  }

  /// A snapshot applied during a drag or fling waits for the scroll to end,
  /// which reports from where the viewport stopped.
  @override
  void _reportReadingProgressUnlessScrolling() {
    final isScrolling =
        _scrollController.hasClients &&
        _scrollController.position.isScrollingNotifier.value;
    if (!isScrolling) {
      _reportReadingProgress();
    }
  }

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
    list.noteSeenRowTop();
    var index = list.newestSeenMessageIndex ?? -1;
    while (index >= 0 && _messages[index].eventId == null) {
      index--;
    }
    if (index < 0) {
      return;
    }
    // Local echoes have no event yet; the user's own messages being sent
    // need no reading.
    final reachedLatest =
        !_isFocused &&
        _messages.skip(index + 1).every((message) => message.eventId == null);
    if (_covers(_sendingRead, index, reachedLatest) ||
        _covers(_confirmedRead, index, reachedLatest)) {
      return;
    }
    final report = (
      eventId: _messages[index].eventId!,
      reachedLatest: reachedLatest,
    );
    _sendingRead = report;
    unawaited(_sendReadPosition(report));
  }

  bool _covers(_ReadReport? report, int index, bool reachedLatest) {
    if (report == null) {
      return false;
    }
    final reportIndex = _messages.lastIndexWhere(
      (message) => message.eventId == report.eventId,
    );
    return reportIndex > index ||
        (reportIndex == index && (report.reachedLatest || !reachedLatest));
  }

  /// The hub sends again what failed once sync recovers; a failed report is
  /// also sent again by the next one that gets here.
  Future<void> _sendReadPosition(_ReadReport report) async {
    final roomId = widget.roomId;
    try {
      await Hub.markRoomReadUpTo(
        roomId,
        report.eventId,
        reachedLatest: report.reachedLatest,
      );
      if (mounted && roomId == widget.roomId) {
        _confirmedRead = report;
      }
    } on HubException catch (error) {
      if (mounted && roomId == widget.roomId) {
        showHubErrorSnackBar(
          context,
          context.l10n.chatRoomMarkAsReadFailed,
          error,
          kind: ErrorVisibility.background,
        );
      }
    } finally {
      if (identical(_sendingRead, report)) {
        _sendingRead = null;
      }
    }
  }

  bool _handleReadingScroll(ScrollNotification notification) {
    switch (notification) {
      case UserScrollNotification(direction: != ScrollDirection.idle):
        _settleReadingStartByUser();
      case ScrollUpdateNotification():
        _messageListKey.currentState?.noteSeenRowTop();
      case ScrollEndNotification():
        _reportReadingProgress();
    }
    return false;
  }
}

typedef _ReadReport = ({String eventId, bool reachedLatest});

enum _ReadingStart {
  /// Until the live timeline's first snapshot shows whether its read marker
  /// is loaded.
  awaitingSnapshot,

  /// Asking whether unread messages wait beyond the loaded ones.
  checkingUnloaded,

  /// Loading a focused timeline around where the unread messages start.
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
