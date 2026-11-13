part of 'chat_timeline.dart';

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
/// counts as read once that is the newest message there is. While the user
/// cannot be looking at the room, because the window is out of use, another
/// route covers it or a thread took over its area, nothing counts as read,
/// and what the viewport shows is reported when they come back.
///
/// What comes after the newest message without showing as one, like a call
/// ringing on, is read by reporting that message again: see [_onRoomUpdate].
class _ReadingPosition {
  _ReadingPosition(this._view);

  final ChatTimeline _view;

  BuildContext get context => _view.context;

  _ReadingStart _readingStart = _ReadingStart.awaitingSnapshot;

  /// The event the focused timeline being opened for the unread messages is
  /// loaded around.
  String? _unreadFocusEventId;

  /// The oldest unread message as the hub placed it when the room opened,
  /// which may since have been deleted and hidden.
  String? _unreadStartMessageId;

  /// The message the divider shows above: the first shown one from
  /// [_unreadStartMessageId] on.
  String? _unreadDividerMessageId;

  /// The first shown message from someone else that the room's read marker
  /// counts as unread, for the [_markedUnreadFor] it was found for.
  String? _markedUnreadMessageId;
  ({List<ChatMessage> messages, String? marker})? _markedUnreadFor;

  /// The newest message the viewport showed in full since the room opened,
  /// and where it is in [_newestSeenIndexIn].
  String? _newestSeenMessageId;
  int _newestSeenIndex = -1;
  List<ChatMessage>? _newestSeenIndexIn;

  /// Messages from others below the newest one the user has read, which the
  /// jump-to-bottom button shows; see [_countNewMessages].
  int _newMessageCount = 0;

  /// What the hub confirmed, and what it is sending: only a confirmed report
  /// is not sent again.
  _ReadReport? _confirmedRead;
  _ReadReport? _sendingRead;

  late final AppLifecycleListener _resumeListener;
  StreamSubscription<RoomSummary>? _roomUpdatesSubscription;

  /// What the room counted unread when it was last heard of, and whether
  /// that has grown since its end was last reported: see [_onRoomUpdate].
  int _unreadCount = 0;
  bool _hasUnreadPastEnd = false;

  /// Whether no route covers this page. Two panes share one route, so the
  /// room list beside the page does not count.
  bool _isOnTopRoute = true;

  /// Whether the room's timeline shows, as opposed to staying laid out behind
  /// the thread that took over its area.
  bool _isRoomTimelineShown = true;

  void _initReadingStart(String? initialJumpEventId) {
    _resumeListener = AppLifecycleListener(onResume: _reportOnceInView);
    if (!_view._isThread) {
      _roomUpdatesSubscription = HubEvents.roomUpdates(_view.roomId)
          .listen(_onRoomUpdate);
    }
    if (_view._isThread || initialJumpEventId != null) {
      _readingStart = _ReadingStart.settled;
    }
  }

  void _dispose() {
    _resumeListener.dispose();
    unawaited(_roomUpdatesSubscription?.cancel());
  }

  /// A room that counts more unread than before may have got an event that
  /// shows as no message of its own. No new message will have the room's end
  /// reported again then, so the report of it goes out anew, for the hub to
  /// read the room up to that event. A count that only stays cannot be read
  /// away, and is left alone.
  void _onRoomUpdate(RoomSummary room) {
    final unreadCount = room.unreadCount + room.unreadMentionsCount;
    final hasMoreUnread = unreadCount > _unreadCount;
    _unreadCount = unreadCount;
    if (context.mounted && hasMoreUnread) {
      _hasUnreadPastEnd = true;
      _reportOnceInView();
    }
  }

  /// Until the room is placed where it opens, its list is laid out but not
  /// shown, so it does not show the newest messages first.
  bool get _hidesMessagesUntilPlaced => _readingStart != _ReadingStart.settled;

  void _followUnreadDivider() {
    _unreadDividerMessageId = _shownUnreadStart(_unreadStartMessageId);
  }

  _PendingJump? _readingStartJump() {
    switch (_readingStart) {
      case _ReadingStart.awaitingSnapshot when !_view._isFocused:
        final start = _startUnreadAt(_view._liveTimeline.readMarkerMessageId);
        if (start != null) {
          return start;
        }
        _readingStart = _ReadingStart.checkingUnloaded;
        final saved = _ReadingPositions.of(_view.roomId);
        if (saved != null &&
            _view._messages.any((m) => m.id == saved.messageId)) {
          return _PendingJump.restore(saved);
        }
        return null;
      case _ReadingStart.awaitingFocusedUnread
          when _view._isFocused &&
              _view._focusedTimeline?.focusedEventId == _unreadFocusEventId:
        final start = _startUnreadAt(
          _view._focusedTimeline?.readMarkerMessageId,
        );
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
    final start = _view._timelineMessages.indexWhere(
      (message) => message.id == oldestUnreadMessageId,
    );
    if (start < 0) {
      return null;
    }
    final shownIds = {for (final message in _view._messages) message.id};
    for (final message in _view._timelineMessages.skip(start)) {
      if (shownIds.contains(message.id) && !message.isMe) {
        return message.id;
      }
    }
    return null;
  }

  void _onLiveTimelineOpened() {
    if (_readingStart == _ReadingStart.checkingUnloaded) {
      unawaited(_openUnloadedUnreadMessages());
    }
  }

  void _onLiveTimelineOpenFailed() {
    if (_readingStart != _ReadingStart.settled) {
      _settleReadingStart();
    }
  }

  /// Unread messages older than the live timeline loaded are shown in a
  /// focused timeline, which the hub tells where to load.
  Future<void> _openUnloadedUnreadMessages() async {
    final roomId = _view.roomId;
    final String? eventId;
    try {
      eventId = await Hub.timelineUnloadedOldestUnreadEvent(roomId);
    } on HubException {
      if (context.mounted && _readingStart == _ReadingStart.checkingUnloaded) {
        _settleReadingStart();
      }
      return;
    }
    if (!context.mounted || _readingStart != _ReadingStart.checkingUnloaded) {
      return;
    }
    if (eventId == null) {
      _settleReadingStart();
      return;
    }
    _readingStart = _ReadingStart.awaitingFocusedUnread;
    _unreadFocusEventId = eventId;
    final generation = ++_view._focusRequestGeneration;
    final timeline = _view._host.timelineFactory(
      roomId,
      focusedEventId: eventId,
    );
    final FocusedTimelineOpening opening;
    try {
      opening = await timeline.open();
    } on HubException {
      timeline.dispose();
      if (context.mounted &&
          _readingStart == _ReadingStart.awaitingFocusedUnread) {
        _settleReadingStart();
      }
      return;
    }
    final isWanted =
        context.mounted &&
        generation == _view._focusRequestGeneration &&
        _readingStart == _ReadingStart.awaitingFocusedUnread &&
        opening.threadRootEventId == null;
    if (!isWanted) {
      timeline.dispose();
      if (context.mounted &&
          _readingStart == _ReadingStart.awaitingFocusedUnread) {
        _settleReadingStart();
      }
      return;
    }
    _view._showFocusedTimeline(timeline, null);
  }

  /// Whether or not the list got there, e.g. when the message went away
  /// meanwhile. A restored position waits for the hub to tell whether
  /// unread messages wait beyond the loaded ones.
  void _onReadingStartPlaced() {
    if (_readingStart == _ReadingStart.placing) {
      _settleReadingStart();
    }
  }

  /// Whatever the user does themselves wins over where the room was about
  /// to open.
  void _settleReadingStartByUser() {
    if (_readingStart != _ReadingStart.settled) {
      _settleReadingStart();
    }
  }

  void _settleReadingStart() {
    _view._update(() {
      _readingStart = _ReadingStart.settled;
      _unreadFocusEventId = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (context.mounted) {
        _updateNewMessageCount();
        _reportReadingProgress();
      }
    });
  }

  /// A snapshot applied during a drag or fling waits for the scroll to end,
  /// which reports from where the viewport stopped.
  void _reportReadingProgressUnlessScrolling() {
    _updateNewMessageCount();
    final isScrolling =
        _view._scrollController.hasClients &&
        _view._scrollController.position.isScrollingNotifier.value;
    if (!isScrolling) {
      _reportReadingProgress();
    }
  }

  void _updateNewMessageCount() {
    final count = _countNewMessages();
    if (count != _newMessageCount) {
      _view._update(() => _newMessageCount = count);
    }
  }

  /// Counts what the unread divider would cover below the viewport: shown
  /// messages from others after both the read marker and the newest message
  /// seen here, so it drops as the user reads, here or on another device.
  /// Threads have no read marker and count only what arrived after the
  /// newest reply seen. A focused timeline has not loaded the newest
  /// messages, so it counts none.
  int _countNewMessages() {
    if (_view._isFocused ||
        _readingStart != _ReadingStart.settled ||
        _view._isLoading) {
      return 0;
    }
    var start = _noteNewestSeenIndex() + 1;
    if (start <= 0) {
      return 0;
    }
    if (!_view._isThread) {
      final marked = _shownMarkedUnreadMessageId();
      if (marked == null) {
        return 0;
      }
      start = math.max(
        start,
        _view._messages.lastIndexWhere((message) => message.id == marked),
      );
    }
    var count = 0;
    for (final message in _view._messages.skip(start)) {
      if (!message.isMe &&
          !message.isSystem &&
          message.eventId != null &&
          !message.isDeleted) {
        count++;
        if (count > maxShownNewMessageCount) {
          break;
        }
      }
    }
    return count;
  }

  /// The hub moves the read marker without changing any message, so it is
  /// looked up again whenever either changed.
  String? _shownMarkedUnreadMessageId() {
    final marker = _view._liveTimeline.readMarkerMessageId;
    final markedFor = _markedUnreadFor;
    if (markedFor == null ||
        !identical(markedFor.messages, _view._timelineMessages) ||
        markedFor.marker != marker) {
      _markedUnreadMessageId = _shownUnreadStart(marker);
      _markedUnreadFor = (messages: _view._timelineMessages, marker: marker);
    }
    return _markedUnreadMessageId;
  }

  /// Returns the index in [_messages] of the newest message seen in full
  /// since the room opened, or -1 before any was.
  int _noteNewestSeenIndex() {
    if (!identical(_newestSeenIndexIn, _view._messages)) {
      _newestSeenIndex = _survivingSeenIndex(_newestSeenIndexIn);
      _newestSeenIndexIn = _view._messages;
    }
    // Until the list is built again it answers for the messages it was last
    // given, where the index means another message.
    final list = _view._messageListKey.currentState;
    final seen =
        list != null && identical(list.widget.messages, _view._messages)
        ? list.newestSeenMessageIndex
        : null;
    if (seen != null && seen > _newestSeenIndex) {
      _newestSeenIndex = seen;
      _newestSeenMessageId = _view._messages[seen].id;
    }
    return _newestSeenIndex;
  }

  /// A seen message that is no longer shown (redacted and hidden) hands
  /// the boundary to the nearest older message still shown, so what was
  /// seen after it isn't counted as new again.
  int _survivingSeenIndex(List<ChatMessage>? previous) {
    final seenId = _newestSeenMessageId;
    if (seenId == null) {
      return -1;
    }
    final index = _view._messages.lastIndexWhere(
      (message) => message.id == seenId,
    );
    if (index >= 0 || previous == null) {
      return index;
    }
    final previousIndex = previous.lastIndexWhere(
      (message) => message.id == seenId,
    );
    final shownIds = {
      for (final (i, message) in _view._messages.indexed) message.id: i,
    };
    for (var i = previousIndex - 1; i >= 0; i--) {
      final survivor = shownIds[previous[i].id];
      if (survivor != null) {
        _newestSeenMessageId = previous[i].id;
        return survivor;
      }
    }
    _newestSeenMessageId = null;
    return -1;
  }

  void didChangeDependencies() {
    final wasOnTopRoute = _isOnTopRoute;
    _isOnTopRoute = isRouteOnTop(context);
    if (_isOnTopRoute && !wasOnTopRoute) {
      _reportOnceInView();
    }
  }

  /// Takes note during build or layout, which the report then waits out.
  void _noteRoomTimelineShown({required bool isShown}) {
    final wasShown = _isRoomTimelineShown;
    _isRoomTimelineShown = isShown;
    if (isShown && !wasShown) {
      _reportOnceInView();
    }
  }

  /// Waits for a frame because a snapshot applied while the list was not laid
  /// out has changed [_messages] but not yet the list, whose indices would
  /// not match.
  void _reportOnceInView() {
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (context.mounted) {
          _reportReadingProgressUnlessScrolling();
        }
      })
      ..ensureVisualUpdate();
  }

  /// Every platform reports a window that is hidden, unfocused or in the
  /// background as something other than resumed. Before the first report
  /// there is no sign of any of that.
  bool get _isWindowInUse {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  void _reportReadingProgress() {
    // Only the main timeline counts towards the room's unread state, and
    // its position is the one kept for the room.
    if (_view._isThread ||
        _readingStart != _ReadingStart.settled ||
        _view._isLoading) {
      return;
    }
    final list = _view._messageListKey.currentState;
    if (list == null) {
      return;
    }
    if (!_view._isFocused) {
      _ReadingPositions.remember(_view.roomId, list.readingPosition);
    }
    if (!_isWindowInUse || !_isOnTopRoute || !_isRoomTimelineShown) {
      return;
    }
    list.noteSeenRowTop();
    var index = list.newestSeenMessageIndex ?? -1;
    while (index >= 0 && _view._messages[index].eventId == null) {
      index--;
    }
    if (index < 0) {
      return;
    }
    // Local echoes have no event yet; the user's own messages being sent
    // need no reading.
    final reachedLatest =
        !_view._isFocused &&
        _view._messages
            .skip(index + 1)
            .every((message) => message.eventId == null);
    final seen = _view._messages[index];
    // Who has seen the line of a folded run has seen all it stands for.
    final newestSeen =
        _view._deletedRuns.foldedRunOf(seen.id)?.members.last ?? seen;
    final report = (
      eventId: newestSeen.eventId ?? seen.eventId!,
      reachedLatest: reachedLatest,
    );
    final readsEndAgain = reachedLatest && _hasUnreadPastEnd;
    if (_covers(_sendingRead, report) ||
        (!readsEndAgain && _covers(_confirmedRead, report))) {
      return;
    }
    if (reachedLatest) {
      _hasUnreadPastEnd = false;
    }
    _sendingRead = report;
    unawaited(_sendReadPosition(report));
  }

  /// Compared in the timeline itself, as a run of deleted messages grows
  /// without its line moving.
  bool _covers(_ReadReport? report, _ReadReport next) {
    if (report == null) {
      return false;
    }
    final timeline = _view._timelineMessages;
    final reportIndex = timeline.lastIndexWhere(
      (message) => message.eventId == report.eventId,
    );
    final nextIndex = timeline.lastIndexWhere(
      (message) => message.eventId == next.eventId,
    );
    return reportIndex > nextIndex ||
        (reportIndex == nextIndex &&
            (report.reachedLatest || !next.reachedLatest));
  }

  /// The hub sends again what failed once sync recovers; a failed report is
  /// also sent again by the next one that gets here.
  Future<void> _sendReadPosition(_ReadReport report) async {
    final roomId = _view.roomId;
    try {
      await Hub.markRoomReadUpTo(
        roomId,
        report.eventId,
        reachedLatest: report.reachedLatest,
        showsDeletedMessages: _view._showDeletedMessages,
      );
      if (context.mounted && roomId == _view.roomId) {
        _confirmedRead = report;
        // What the room counted while this was on its way may have come
        // after the hub took it.
        if (_hasUnreadPastEnd) {
          _reportOnceInView();
        }
      }
    } on HubException catch (error) {
      if (context.mounted && roomId == _view.roomId) {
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

  bool _handleListNotification(Notification notification) {
    switch (notification) {
      // Messages arriving below the viewport and changed row heights correct
      // the scroll offset without it counting as scrolling.
      case ScrollMetricsNotification():
        _view._updateJumpToBottomButtonVisibility();
      case UserScrollNotification(direction: != ScrollDirection.idle):
        _settleReadingStartByUser();
      case UserScrollNotification():
        _view._jumps._onUserScrollEnded();
      case ScrollUpdateNotification():
        _view._messageListKey.currentState?.noteSeenRowTop();
        _updateNewMessageCount();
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
  static final Map<String, ReadingPosition> _byRoomId = {};

  static ReadingPosition? of(String roomId) => _byRoomId[roomId];

  static void remember(String roomId, ReadingPosition? position) {
    if (position == null) {
      _byRoomId.remove(roomId);
    } else {
      _byRoomId[roomId] = position;
    }
  }

  static void clear() => _byRoomId.clear();
}
