import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/pages/chat_room/deleted_runs.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/chat_room/pinned/pinned_messages_page.dart';
import 'package:meteor/pages/chat_room/timeline/jump_buttons.dart';
import 'package:meteor/pages/chat_room/timeline_pagination.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/chat_sounds.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/one_at_a_time.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/route_on_top.dart';

part 'reading_position.dart';
part 'jumps.dart';

/// Forgets what the chat room's timelines keep across visits.
void clearTimelineCaches() {
  _ReadingPositions.clear();
  _Jumps._forgetJumpToDateSupport();
}

/// Creates the timelines a [ChatRoomPage] shows; tests substitute fakes.
typedef ChatTimelineFactory = ChatTimelineSource Function(
  String roomId, {
  String? threadRootEventId,
  String? focusedEventId,
});

/// A message to scroll to once it shows up in the list.
class _PendingJump {
  final String? eventId;
  final String? messageId;

  /// Off right after swapping timelines, where there is no position to
  /// animate from.
  final bool animate;

  /// Set to put the viewport back there instead of showing the message.
  final ReadingPosition? restoring;

  /// Places the message at the top of the viewport, unhighlighted, instead
  /// of showing it off.
  final bool isUnreadStart;

  /// Set to show the first message sent at or after this time instead of a
  /// given one.
  final DateTime? since;

  /// Set to put the message's row back where it was before a jump away
  /// from it: this far above the viewport's bottom edge.
  final double? returnOffset;

  const _PendingJump.event(String this.eventId, {this.animate = true})
    : messageId = null,
      restoring = null,
      isUnreadStart = false,
      since = null,
      returnOffset = null;

  const _PendingJump.message(String this.messageId)
    : eventId = null,
      animate = true,
      restoring = null,
      isUnreadStart = false,
      since = null,
      returnOffset = null;

  const _PendingJump.unreadStart(String this.messageId)
    : eventId = null,
      animate = false,
      restoring = null,
      isUnreadStart = true,
      since = null,
      returnOffset = null;

  _PendingJump.restore(ReadingPosition this.restoring)
    : eventId = null,
      messageId = restoring.messageId,
      animate = false,
      isUnreadStart = false,
      since = null,
      returnOffset = null;

  const _PendingJump.since(DateTime this.since)
    : eventId = null,
      animate = true,
      messageId = null,
      restoring = null,
      isUnreadStart = false,
      returnOffset = null;

  /// Back to [point], by its event where it has one, as another timeline
  /// gives the same event another message id.
  _PendingJump.returnTo(_ReturnPoint point)
    : eventId = point.eventId,
      messageId = point.messageId,
      animate = false,
      restoring = null,
      isUnreadStart = false,
      since = null,
      returnOffset = point.pixelsAboveRow;

  bool matches(ChatMessage message) {
    if (since case final since?) {
      return !message.timestamp.isBefore(since);
    }
    return eventId != null
        ? message.eventId == eventId
        : message.id == messageId;
  }
}

/// Where the viewport was before a jump away from it, which the
/// button above the jump-to-bottom one leads back to.
class _ReturnPoint {
  final String messageId;
  final String? eventId;

  /// See [ReadingPosition.pixelsAboveRow].
  final double pixelsAboveRow;

  const _ReturnPoint({
    required this.messageId,
    required this.eventId,
    required this.pixelsAboveRow,
  });
}

/// A focused timeline already opened around [eventId].
class _PreparedFocus {
  final String eventId;
  final ChatTimelineSource timeline;
  final FocusedTimelineOpening opening;

  const _PreparedFocus(this.eventId, this.timeline, this.opening);
}

/// What a [ChatTimeline] needs from the page that shows it.
abstract interface class ChatTimelineHost {
  ChatTimelineFactory get timelineFactory;

  /// The page's selection of messages, which follows the shown ones.
  MessageSelectionController get selection;

  /// The user's own deletions, which buzz as their messages crumble away.
  OwnDeletions get ownDeletions;
  void focusComposer();

  /// A restored draft may reply to or edit a message just loaded.
  void resolveDraftTargetFromTimeline();
  void openThread(String rootEventId, {String? jumpToEventId});

  /// See the page's reply moves by keyboard.
  void continueReplyMoveWith(List<ChatMessage> messages);
  void continueReplyMoveWithPagination();

  /// After a timeline snapshot changed the shown messages.
  void onMessagesApplied();

  /// The live timeline changed in a way [ChatSounds] may want heard, whether
  /// it is shown or a focused one is.
  void cueChatSound(ChatSoundCue cue);
}

/// Shows a chat room's timeline: the live one, or a focused one loaded
/// around a message the user jumped to, and keeps the message list, its
/// scroll position and pagination in step with it.
class ChatTimeline extends ChangeNotifier {
  ChatTimeline(
    this._host, {
    required this.context,
    required this.roomId,
    required this.threadRootEventId,
  });

  final ChatTimelineHost _host;
  final BuildContext context;
  final String roomId;
  final String? threadRootEventId;

  bool get _isThread => threadRootEventId != null;
  void _continueReplyMoveWith(List<ChatMessage> messages) =>
      _host.continueReplyMoveWith(messages);
  void _continueReplyMoveWithPagination() =>
      _host.continueReplyMoveWithPagination();
  void _onMessagesApplied() => _host.onMessagesApplied();

  late final _ReadingPosition _reading = _ReadingPosition(this);
  late final _Jumps _jumps = _Jumps(this);

  void _update(VoidCallback change) {
    change();
    notifyListeners();
  }

  late final StreamSubscription<PinnedMessages> _pinnedMessagesSubscription;
  late final StreamSubscription<SyncStatus> _syncStatusSubscription;

  /// Opens the timeline, where the user left off reading or at
  /// [initialJumpEventId].
  void start({
    required String? initialJumpEventId,
    required int unreadMentionsCount,
  }) {
    _scrollController.addListener(_onScroll);
    _pinnedMessagesSubscription = HubEvents.pinnedMessages.listen((pinned) {
      if (context.mounted && !_isThread && pinned.roomId == roomId) {
        _applyPinnedMessages(pinned);
      }
    });
    _syncStatusSubscription = HubEvents.syncState.listen(_onSyncStatus);
    _reading._initReadingStart(initialJumpEventId);
    _attachTimeline();
    _jumps._initJumps(unreadMentionsCount);
    if (initialJumpEventId case final eventId?) {
      _jumpToEvent(eventId, isOpening: true);
    }
  }

  void didChangeDependencies() {
    _reading.didChangeDependencies();
    final showDeletedMessages =
        AppSettingsScope.maybeOf(context)?.showDeletedMessages ?? true;
    _animateMessageDeletion =
        AppSettingsScope.maybeOf(context)?.animateMessageDeletion ?? true;
    if (showDeletedMessages != _showDeletedMessages) {
      _showDeletedMessages = showDeletedMessages;
      // Not applied right away: it notifies the selection's listeners, which
      // must not rebuild while this page is building.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // A timeline still loading is filtered once its messages arrive.
        if (context.mounted && !_isLoading) {
          _applyMessagesSnapshot(_timelineMessages);
        }
      });
    }
  }

  /// With [keepShownOpen], something else took over the timeline shown and
  /// disposes it.
  @override
  void dispose({bool keepShownOpen = false}) {
    _reading._dispose();
    _detachTimeline(keepShownOpen: keepShownOpen);
    _discardDissolves();
    _preparedSearchFocus?.timeline.dispose();
    _preparedSearchFocus = null;
    _pinnedMessagesSubscription.cancel();
    _syncStatusSubscription.cancel();
    _pagination.dispose();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  /// The messages shown, without those hidden by the settings.
  List<ChatMessage> get messages => _messages;

  /// All of the shown timeline's messages, also those hidden.
  List<ChatMessage> get timelineMessages => _timelineMessages;

  /// The timeline shown: the focused one while the user looks at a jump's
  /// target, else the live one.
  ChatTimelineSource get source => _timeline;
  ChatTimelineSource? get focusedTimeline => _focusedTimeline;
  bool get isFocused => _isFocused;
  bool get isLoading => _isLoading;
  bool get hasOpenFailed => _hasTimelineOpenFailed;
  void reopen() => _reopenTimeline();
  GlobalKey<MessageListState> get messageListKey => _messageListKey;
  ScrollController get scrollController => _scrollController;
  TimelinePaginationController get pagination => _pagination;
  int get messageDataRevision => _messageDataRevision;
  int get messageExtentRevision => _messageExtentRevision;
  int get generation => _timelineGeneration;

  /// Captures of the rows whose deletion dissolves them, unless the settings
  /// turned the animation off.
  DissolveCaptures? get dissolveCaptures =>
      _animateMessageDeletion ? _dissolveCaptures : null;
  Map<String, MessageDissolve> get dissolvingMessages => _dissolvingMessages;

  /// The one message that was just added below the others while the newest
  /// are followed, for as long as it takes to build its row. Several at
  /// once, history and jumps bring none.
  String? get enteringMessageId => _enteringMessageId;

  /// The lines over runs of deleted messages, by the id of the message whose
  /// row shows each.
  Map<String, DeletedRunHeader> get deletedRunHeaders => _deletedRuns.headers;

  /// The messages a run that was just unfolded brought back, for as long as
  /// it takes to build their rows.
  Set<String> get revealedMessageIds => _revealedMessageIds;

  /// Unfolds or folds the run whose header the row of [headerMessageId]
  /// shows.
  void toggleDeletedRun(String headerMessageId) =>
      _toggleDeletedRun(headerMessageId);
  void finishDissolving(String messageId) => _finishDissolving(messageId);

  PinnedMessages? get pinnedMessages => _pinnedMessages;
  PinnedBannerSelection get pinnedBannerSelection => _pinnedBannerSelection;
  void showNextPinnedMessage() => _showNextPinnedMessage();
  Future<void> openPinnedMessages() => _openPinnedMessages();
  Future<void> openMessageSearch() => _openMessageSearch();
  Future<bool> fetchReplyDetails(String replyEventId) =>
      _fetchReplyDetails(replyEventId);
  void jumpToEvent(String eventId) => _jumpToEvent(eventId);
  void returnToLive() => _returnToLive();
  void onSyncedUnreadMentionCount(int count) =>
      _jumps._onUnreadMentionCount(count);

  bool get showJumpToBottomButton => _showJumpToBottomButton;
  void jumpToBottom() => _onJumpToBottomPressed();
  int get newMessageCount => _reading._newMessageCount;
  String? get unreadDividerMessageId => _reading._unreadDividerMessageId;
  bool get hidesMessagesUntilPlaced =>
      _reading._hidesMessagesUntilPlaced || _placingJump != null;
  bool handleListNotification(Notification notification) =>
      _reading._handleListNotification(notification);
  void noteRoomTimelineShown({required bool isShown}) =>
      _reading._noteRoomTimelineShown(isShown: isShown);

  bool get canJumpToDate => _jumps._canJumpToDate;
  Future<void> pickDateToJumpTo() => _jumps._pickDateToJumpTo();
  bool get hasReturnPoints => _jumps._hasReturnPoints;
  void returnToPreviousPoint() => _jumps._returnToPreviousPoint();
  List<String> get pendingMentionEventIds => _jumps._pendingMentionEventIds;
  void jumpToNextUnreadMention() => _jumps._jumpToNextUnreadMention();

  static const double _jumpToBottomButtonViewportThreshold = 1;

  final ScrollController _scrollController = ScrollController();
  final GlobalKey<MessageListState> _messageListKey =
      GlobalKey<MessageListState>();

  late ChatTimelineSource _liveTimeline;
  late StreamSubscription<int> _liveTimelineChangesSubscription;
  late StreamSubscription<TimelineLifecycle> _liveTimelineLifecycleSubscription;

  /// Shown instead of [_liveTimeline] after jumping to a message that was not
  /// loaded; the live timeline stays open meanwhile, so going back is instant.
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
  List<ChatMessage> _timelineMessages = [];
  bool _showDeletedMessages = true;
  bool _animateMessageDeletion = true;

  final DissolveCaptures _dissolveCaptures = DissolveCaptures();

  /// Rows of messages deleted while on screen that are still crumbling away,
  /// by message id. While deleted messages are hidden, these stay in
  /// [_messages] until done.
  Map<String, MessageDissolve> _dissolvingMessages = const {};
  String? _enteringMessageId;

  /// The members of the runs the user unfolded, by [DeletedRun.keyOf], so a
  /// run stays unfolded as it grows or joins another.
  final Set<String> _expandedDeletedKeys = {};
  FoldedDeletedRuns _deletedRuns = FoldedDeletedRuns.none;
  Set<String> _revealedMessageIds = const {};

  /// The [_timelineGeneration] the last snapshot came from. A snapshot of
  /// another one replaces messages wholesale, which deletes none of them.
  int? _dissolveBaselineGeneration;

  _PendingJump? _pendingJump;

  /// A jump the list is held back for until it is in place, as the room
  /// opened at it or it came with messages that have nothing in common with
  /// the ones shown before: the list has no position to show first then.
  _PendingJump? _placingJump;

  void _holdUntilPlaced(_PendingJump jump) {
    if (!identical(_placingJump, jump)) {
      _update(() => _placingJump = jump);
    }
  }

  /// Shows the list again whatever jump it was held back for, as another
  /// one takes over.
  void _dropPlacing() {
    if (_placingJump != null) {
      _update(() => _placingJump = null);
    }
  }

  /// Shows the list again unless it is held back for another jump by now.
  void _releasePlacing(_PendingJump jump) {
    if (identical(_placingJump, jump) && context.mounted) {
      _update(() => _placingJump = null);
    }
  }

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

  Future<void> _openMessageSearch() async {
    final message = await Navigator.of(context).push<ChatMessage>(
      MaterialPageRoute(
        builder: (context) => RoomMessageSearchPage(
          roomId: roomId,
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
    if (!context.mounted) {
      preparedFocus?.timeline.dispose();
      return;
    }
    if (message != null) {
      _host.focusComposer();
    }
    final eventId = message?.eventId;
    if (preparedFocus != null && preparedFocus.eventId == eventId) {
      _jumps._rememberReturnPoint();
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
    _jumps._rememberReturnPoint();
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

    final timeline = _host.timelineFactory(
      roomId,
      threadRootEventId: threadRootEventId,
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
    if (!context.mounted || generation != _searchFocusGeneration || !isShown) {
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
  /// [isOpening] for the jump the room opens at, which places the list
  /// there before it shows it, rather than scrolling it there.
  void _jumpToEvent(
    String eventId, {
    bool returnable = true,
    bool isOpening = false,
    VoidCallback? onShown,
  }) {
    if (returnable) {
      _jumps._rememberReturnPoint();
    }
    _dropPlacing();
    _reading._settleReadingStartByUser();
    _focusRequestGeneration++;
    // Even the oldest member, whose row is shown, shows only the run's line.
    final unfoldingJump = _PendingJump.event(eventId, animate: !isOpening);
    if (_unfoldRunHiding(unfoldingJump)) {
      if (isOpening) {
        _holdUntilPlaced(unfoldingJump);
      }
      _pendingJump = unfoldingJump;
      _applyMessagesSnapshot(_timelineMessages);
      onShown?.call();
      return;
    }
    if (_hasMessageWithEventId(eventId)) {
      final jump = _PendingJump.event(eventId, animate: !isOpening);
      if (isOpening) {
        _holdUntilPlaced(jump);
      }
      _scrollToJump(jump);
      onShown?.call();
      return;
    }
    if (_timelineMessages.any(
      (message) => message.eventId == eventId && message.isDeleted,
    )) {
      // Hidden by the settings.
      return;
    }
    final liveMessages = _isFocused ? _liveTimeline.readMessages() : null;
    if (liveMessages?.any((message) => message.eventId == eventId) ?? false) {
      _returnToLive(jump: _PendingJump.event(eventId, animate: false));
      onShown?.call();
      return;
    }
    // The room's newest messages are no place to show while the ones it
    // opens at load.
    final _PendingJump? openingJump;
    if (isOpening) {
      openingJump = _PendingJump.event(eventId, animate: false);
      _holdUntilPlaced(openingJump);
    } else {
      openingJump = null;
    }
    unawaited(
      _openFocusedTimeline(eventId, jump: openingJump, onShown: onShown),
    );
  }

  /// Loads a focused timeline around [eventId] and shows [jump] there, or
  /// the event itself; see [_jumpToEvent] for [onShown].
  Future<void> _openFocusedTimeline(
    String eventId, {
    _PendingJump? jump,
    VoidCallback? onShown,
  }) async {
    final generation = _focusRequestGeneration;
    final timeline = _host.timelineFactory(
      roomId,
      threadRootEventId: threadRootEventId,
      focusedEventId: eventId,
    );
    final FocusedTimelineOpening opening;
    try {
      opening = await timeline.open();
    } on HubException {
      timeline.dispose();
      if (jump != null) {
        _releasePlacing(jump);
      }
      if (context.mounted && generation == _focusRequestGeneration) {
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
    if (!context.mounted || generation != _focusRequestGeneration) {
      timeline.dispose();
      if (jump != null) {
        _releasePlacing(jump);
      }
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
      if (jump != null) {
        _releasePlacing(jump);
      }
      _host.openThread(threadRootEventId, jumpToEventId: eventId);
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
        ? _reading._unreadDividerMessageId
        : _messages.where(jump.matches).firstOrNull?.id;
    if (targetId() == null) {
      if (isReadingStart) {
        _pendingJump = null;
        _reading._onReadingStartPlaced();
      }
      // It waits for messages that may never come, and the list is not to
      // stay held back meanwhile.
      _releasePlacing(jump);
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted) {
        return;
      }
      if (_pendingJump != jump) {
        _releasePlacing(jump);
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
            if (context.mounted) {
              _reading._onReadingStartPlaced();
            }
          }),
        );
        return;
      }
      if (list == null || messageId == null) {
        _releasePlacing(jump);
        return;
      }
      if (jump.returnOffset case final pixelsAboveRow?) {
        _pendingJump = null;
        unawaited(
          list
              .restoreReadingPosition(
                ReadingPosition(
                  messageId: messageId,
                  pixelsAboveRow: pixelsAboveRow,
                ),
              )
              .whenComplete(() => _releasePlacing(jump)),
        );
        return;
      }
      if (identical(_placingJump, jump)) {
        final placed = list.placeAtMessage(messageId);
        if (placed != null) {
          _pendingJump = null;
        }
        unawaited(
          (placed ?? Future.value(false)).whenComplete(
            () => _releasePlacing(jump),
          ),
        );
        return;
      }
      if (list.scrollToMessage(messageId, animate: jump.animate)) {
        _pendingJump = null;
      }
    });
    // A jump that changes nothing else, e.g. from a link, schedules no frame
    // of its own.
    WidgetsBinding.instance.scheduleFrame();
  }

  void _attachTimeline() {
    final timeline = _host.timelineFactory(
      roomId,
      threadRootEventId: threadRootEventId,
    );
    _liveTimeline = timeline;
    _liveTimelineChangesSubscription = timeline.changes.listen((_) {
      if (!context.mounted) {
        return;
      }
      if (identical(timeline, _timeline)) {
        _refreshMessagesFromSnapshot();
      }
      if (identical(timeline, _liveTimeline)) {
        _jumps._onUnreadMentionsMayHaveChanged();
        _cueSoundOfLiveChange();
      }
    });
    _liveTimelineLifecycleSubscription = timeline.lifecycle.listen((event) {
      if (context.mounted && identical(timeline, _timeline)) {
        switch (event) {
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
          if (context.mounted && identical(timeline, _timeline)) {
            _refreshMessagesFromSnapshot();
          }
          if (context.mounted && identical(timeline, _liveTimeline)) {
            _reading._onLiveTimelineOpened();
            _cueSoundOfLiveChange();
          }
        },
        onError: (Object error) {
          if (context.mounted && identical(timeline, _liveTimeline)) {
            _reading._onLiveTimelineOpenFailed();
            _update(() => _hasTimelineOpenFailed = true);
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

  /// The live timeline's messages as [_cueSoundOfLiveChange] saw them last.
  List<ChatMessage> _soundBaseline = const [];

  void _cueSoundOfLiveChange() {
    final live = identical(_liveTimeline, _timeline)
        ? _timelineMessages
        : _liveTimeline.readMessages();
    if (live == null) return;
    final cue = chatSoundCueOf(_soundBaseline, live);
    _soundBaseline = live;
    // A page or thread covering the room keeps it quiet; what came meanwhile
    // is in the baseline, so nothing sounds late once it shows again.
    if (cue != null &&
        _reading._isOnTopRoute &&
        _reading._isRoomTimelineShown) {
      _host.cueChatSound(cue);
    }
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
    if (_pendingJump case final jump?
        when jump.restoring == null && !jump.isUnreadStart) {
      _holdUntilPlaced(jump);
    }
    final messages = timeline.readMessages();
    if (messages != null) {
      _applyMessagesSnapshot(messages, jumpToBottom: jumpToBottom);
    } else if (!_isLoading) {
      _update(() {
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
      if (context.mounted && identical(timeline, _timeline)) {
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
  void _returnToLive({_PendingJump? jump, bool isReturnable = false}) {
    _focusRequestGeneration++;
    if (jump == null && !isReturnable) {
      _jumps._forgetReturnPoints();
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

  void _onHistoryGap(TimelineHistoryGap gap) {
    _pagination.onHistoryGap(
      filled: gap.filled,
      reachedStart: gap.reachedStart,
    );
  }

  void _reopenTimeline() {
    _update(() => _hasTimelineOpenFailed = false);
    _detachTimeline();
    _attachTimeline();
  }

  void _onSyncStatus(SyncStatus status) {
    final recovered =
        status.state == SyncState.idle && _lastSyncState != SyncState.idle;
    _lastSyncState = status.state;
    if (!recovered || !context.mounted) {
      return;
    }
    if (_hasTimelineOpenFailed) {
      _reopenTimeline();
    }
    _pagination.onSyncRecovered();
  }

  Future<void> _loadPinnedMessages() async {
    try {
      final pinned = await Hub.pinnedMessages(roomId);
      // A live update may already have delivered a newer list.
      if (context.mounted && _pinnedMessages == null) {
        _applyPinnedMessages(pinned);
      }
    } on HubException {
      // The banner appears with the next `pinned_messages` event instead.
    }
  }

  void _applyPinnedMessages(PinnedMessages pinned) {
    _update(() {
      _pinnedMessages = pinned;
      _pinnedBannerSelection = _pinnedBannerSelection.update(
        pinned.newestFirst.map((pinned) => pinned.eventId).toList(),
      );
    });
  }

  void _showNextPinnedMessage() {
    final selection = _pinnedBannerSelection.next();
    _update(() => _pinnedBannerSelection = selection);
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
        builder: (context) =>
            PinnedMessagesPage(roomId: roomId, initialPinnedMessages: pinned),
      ),
    );
    if (!context.mounted || eventId == null) {
      return;
    }
    final index = _pinnedBannerSelection.eventIds.indexOf(eventId);
    if (index >= 0) {
      _update(() {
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
    MessageDocumentCache.instance.prepare(timelineMessages);
    // As they will be once every message crumbling away has gone.
    final settledRuns = _showDeletedMessages
        ? findDeletedRuns(timelineMessages)
        : const <DeletedRun>[];
    _keepUnfoldedRunsWhole(settledRuns);
    if (_pendingJump case final jump?) {
      _unfoldRunHiding(jump, runs: settledRuns);
    }
    _startDissolvingDeletedMessages(
      previousTimelineMessages,
      timelineMessages,
      settledRuns,
    );
    final runs = _dissolvingMessages.isEmpty
        ? settledRuns
        : _showDeletedMessages
        ? findDeletedRuns(
            timelineMessages,
            isLeaving: (message) => _dissolvingMessages.containsKey(message.id),
          )
        : const <DeletedRun>[];
    final folded = _showDeletedMessages
        ? foldDeletedRuns(
            timelineMessages,
            runs,
            expandedKeys: _expandedDeletedKeys,
          )
        : FoldedDeletedRuns(
            shown: timelineMessages
                .where(
                  (message) =>
                      !message.isDeleted ||
                      _dissolvingMessages.containsKey(message.id),
                )
                .toList(),
            headers: const {},
            runsByHeaderId: const {},
          );
    final messages = folded.shown;
    // A run that folds, unfolds or counts another member changes rows in the
    // middle of the list, whatever that does to its length.
    final headersChanged = !mapEquals(folded.headers, _deletedRuns.headers);
    final previousRuns = _deletedRuns;
    _deletedRuns = folded;
    final change = headersChanged
        ? _MessageListChange.other
        : _classifyMessageListChange(_messages, messages);
    if (change == _MessageListChange.unchanged && !_isLoading) {
      // Only hidden deleted messages changed, yet replies and the draft may
      // point at them.
      if (!_isSameMessageList(previousTimelineMessages, timelineMessages)) {
        _update(() => _messageDataRevision++);
        _host.resolveDraftTargetFromTimeline();
      }
      _reading._updateNewMessageCount();
      // Messages that came in place of the same ones still settle the jump
      // the list is held back for, which may be one to nowhere.
      if (_placingJump != null) {
        _scrollToPendingJump();
      }
      return;
    }

    // A focused timeline only grows at the bottom by paginating forwards,
    // which must not carry the user along.
    final previousMessages = _messages;
    final followsAppended =
        !_isFocused && change == _MessageListChange.append && _isNearBottom;
    final shouldJumpToBottom = jumpToBottom || _isLoading || followsAppended;
    final entering =
        !_isFocused &&
            _isNearBottom &&
            !jumpToBottom &&
            !_isLoading &&
            !headersChanged &&
            _appendsOneMessage(previousMessages, messages)
        ? messages.last.id
        : null;
    final revealed = _membersUnfoldedSince(previousRuns);
    _update(() {
      _messages = messages;
      _enteringMessageId = entering;
      _revealedMessageIds = revealed;
      _reading._followUnreadDivider();
      _messageDataRevision++;
      // Older insertions keep every newer message in place; the list detects
      // the unchanged suffix itself and keeps its measurements.
      if (change != _MessageListChange.olderInserted) {
        _messageExtentRevision++;
      }
      _isLoading = false;
    });
    final readingStartJump = _reading._readingStartJump();
    if (readingStartJump != null) {
      _pendingJump = readingStartJump;
    }
    _host.selection.syncWith(messages);
    _continueReplyMoveWith(messages);
    _host.resolveDraftTargetFromTimeline();
    _onMessagesApplied();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Its row was built in this frame, or not at all.
      if (_enteringMessageId == entering) {
        _enteringMessageId = null;
      }
      if (identical(_revealedMessageIds, revealed)) {
        _revealedMessageIds = const {};
      }
      if (!context.mounted) {
        return;
      }
      if (shouldJumpToBottom && readingStartJump == null) {
        _jumpToBottom();
      }
      _scrollToPendingJump();
      _pagination
        ..loadPreviousMessagesIfNeeded()
        ..onFocusedTimelineScroll();
      _reading._reportReadingProgressUnlessScrolling();
    });
  }

  /// Lets every message that turned from shown to deleted since [previous]
  /// crumble away, if its row is on screen. The user's own deletions buzz
  /// once per batch, as soon as one of them is sure to show its particles.
  ///
  /// One that joins a folded run of [settledRuns] once it has gone leaves
  /// nothing behind, as the run's line counts it then, unless it is the
  /// oldest, whose note turns into that line.
  void _startDissolvingDeletedMessages(
    List<ChatMessage> previous,
    List<ChatMessage> next,
    List<DeletedRun> settledRuns,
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
    Map<String, MessageDissolve>? started;
    final ownDissolves = <OwnDeletionBatch, List<MessageDissolve>>{};
    Map<String, DeletedRun>? foldedRunByMemberId;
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
      final ownBatch = _host.ownDeletions.settle(eventId);
      foldedRunByMemberId ??= foldedRunsByMemberId(
        settledRuns,
        _expandedDeletedKeys,
      );
      final foldedRun = foldedRunByMemberId[message.id];
      final leavesNote =
          _showDeletedMessages &&
          (foldedRun == null || identical(foldedRun.members.first, message));
      final dissolve =
          animate && list != null && list.isMessageOnScreen(message.id)
          ? _dissolveCaptures.capture(
              message.id,
              pixelRatio: pixelRatio,
              leavesNote: leavesNote,
            )
          : null;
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
    OwnDeletionBatch batch,
    List<MessageDissolve> dissolves,
  ) async {
    for (final dissolve in dissolves) {
      if (batch.hasBuzzed || !await dissolve.rasterizes()) {
        continue;
      }
      if (batch.hasBuzzed || !context.mounted || dissolve.isDisposed) {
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
    if (!context.mounted || generation != _timelineGeneration) {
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
    if (!context.mounted || dissolve == null) {
      return;
    }
    _update(() {
      _dissolvingMessages = Map.of(_dissolvingMessages)..remove(messageId);
    });
    dissolve.dispose();
    // It joins the deleted messages next to it only now.
    _applyMessagesSnapshot(_timelineMessages);
  }

  bool _isUnfolded(DeletedRun run) => run.members.any(
    (member) => _expandedDeletedKeys.contains(DeletedRun.keyOf(member)),
  );

  void _keepUnfoldedRunsWhole(List<DeletedRun> runs) {
    for (final run in runs) {
      if (_isUnfolded(run)) {
        _expandedDeletedKeys.addAll(run.members.map(DeletedRun.keyOf));
      }
    }
  }

  /// Unfolds the run that keeps the message [jump] leads to from being
  /// shown, if any: one of [runs], or of those shown now.
  bool _unfoldRunHiding(_PendingJump jump, {List<DeletedRun>? runs}) {
    if (jump.restoring != null || jump.isUnreadStart || jump.since != null) {
      return false;
    }
    for (final run in runs ?? _deletedRuns.runsByHeaderId.values) {
      if (!_isUnfolded(run) && run.members.any(jump.matches)) {
        _expandedDeletedKeys.addAll(run.members.map(DeletedRun.keyOf));
        return true;
      }
    }
    return false;
  }

  void _toggleDeletedRun(String headerMessageId) {
    final run = _deletedRuns.runsByHeaderId[headerMessageId];
    if (run == null) {
      return;
    }
    final keys = run.members.map(DeletedRun.keyOf);
    if (_isUnfolded(run)) {
      _expandedDeletedKeys.removeAll(keys);
    } else {
      _expandedDeletedKeys.addAll(keys);
    }
    _applyMessagesSnapshot(_timelineMessages);
  }

  /// The members shown now that a run folded in [previous] kept hidden.
  Set<String> _membersUnfoldedSince(FoldedDeletedRuns previous) {
    Set<String>? revealed;
    for (final MapEntry(key: headerId, value: run)
        in _deletedRuns.runsByHeaderId.entries) {
      if (!_deletedRuns.headers[headerId]!.isExpanded) {
        continue;
      }
      for (final member in run.members) {
        if (previous.isHidden(member)) {
          (revealed ??= {}).add(member.id);
        }
      }
    }
    return revealed ?? const {};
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

  /// Whether [next] is [previous] with one more message at its end. The
  /// messages are compared by what they are and not by identity, as the one
  /// that was last is read anew when another follows it.
  static bool _appendsOneMessage(
    List<ChatMessage> previous,
    List<ChatMessage> next,
  ) {
    if (previous.isEmpty || next.length != previous.length + 1) {
      return false;
    }
    for (var index = 0; index < previous.length; index++) {
      if (previous[index].id != next[index].id) {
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
    if (context.mounted) {
      notifyListeners();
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

    _update(() {
      _showJumpToBottomButton = shouldShow;
    });
  }

  /// Always shown on a focused timeline, where it leads back to the latest
  /// messages even from the bottom of the loaded ones, and next to the
  /// button back to where a jump left off.
  bool get _shouldShowJumpToBottomButton {
    if (_isFocused || _jumps._hasReturnPoints) {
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
      _jumps._forgetReturnPoints();
      _animateToBottom();
    }
  }

  /// A jump still under way would otherwise pull the list away again, from
  /// where the user just asked to go instead.
  void _abandonJumps() {
    _reading._settleReadingStartByUser();
    _focusRequestGeneration++;
    _pendingJump = null;
    _dropPlacing();
    _messageListKey.currentState?.abandonReveal();
  }

  void _jumpToBottom() {
    if (!_scrollController.hasClients) {
      return;
    }
    _scrollController.jumpTo(_scrollController.position.minScrollExtent);
    if (_showJumpToBottomButton && !_isFocused && !_jumps._hasReturnPoints) {
      _update(() {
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
        duration: Motion.of(context).short4,
        curve: Motion.inPlace,
      ),
    );
  }
}

/// How a freshly pulled message snapshot differs from the displayed list.
enum _MessageListChange { unchanged, append, olderInserted, other }
