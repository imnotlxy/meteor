/// The chat history: the rows of messages and what is shown between them,
/// their estimated extents, selection, deletion animation and jump highlight.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/chat_background.dart';
import 'package:meteor/widgets/typing_dots.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/history_slots.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/pages/chat_room/chat_text_style.dart';
import 'package:meteor/pages/chat_room/deleted_runs.dart';
import 'package:meteor/pages/chat_room/message_list/history_viewport.dart';
import 'package:meteor/pages/chat_room/message_time.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_animated_size.dart';
import 'package:meteor/widgets/route_on_top.dart';

part 'message_list_items.dart';
part 'message_deletion_dissolve.dart';
part 'message_row_entrance.dart';
part 'history_extent_estimator.dart';
part 'message_selection.dart';
part 'message_range_selection.dart';
part 'jump_highlight.dart';
part 'read_only_history.dart';

/// The inputs every message row of a [MessageList] is built from, unlike the
/// per-message ones; when any of them changes, every cached row is rebuilt.
/// A record, so that its equality covers every field.
///
/// `focusedEventId` is the event the shown focused timeline was loaded
/// around, if any. `timelineGeneration` changes whenever another timeline
/// instance is shown, which the reply quotes requested so far were not
/// requested of. `interactionRevision` changes with row state that is only
/// reachable through [MessageRowActions], like pending reactions.
/// `dissolveCaptures` is set when deleted messages crumble away, to picture
/// their rows.
typedef MessageRowInputs = ({
  String roomId,
  String? threadRootEventId,
  String? focusedEventId,
  double chatFontScale,
  int timelineGeneration,
  int interactionRevision,
  MessageSelectionController selection,
  DissolveCaptures? dissolveCaptures,
  MessageRowActions actions,
});

/// The state of loading older history, shown above the oldest message.
///
/// `onOpenPredecessor` opens the room this one replaced, offered once the
/// list reached the start of this room; null when there is none.
typedef HistoryLoadStatus = ({
  bool isLoading,
  bool hasMore,
  bool hasFailed,
  VoidCallback onRetry,
  VoidCallback? onOpenPredecessor,
});

/// The chat history: the messages from the newest at the bottom upwards,
/// with the typing indicator below and the history loading status above
/// them. Rows are materialized around the viewport only, and reused while
/// their inputs stay the same.
class MessageList extends StatefulWidget {
  final List<ChatMessage> messages;

  /// The messages a reply can quote, which include hidden deleted ones.
  final List<ChatMessage> replyTargets;
  final int extentRevision;
  final int messageRevision;
  final Map<String, List<ReadReceiptUser>> readReceiptsByMessageId;
  final List<String> typingUsers;
  final ScrollController scrollController;
  final HistoryLoadStatus history;
  final MessageRowInputs rowInputs;

  /// The rows of deleted messages that are still crumbling away, by message
  /// id.
  final Map<String, MessageDissolve> dissolvingMessages;

  /// The message that was just added below the others while the list
  /// follows the newest, whose row eases in when it is first built.
  final String? enteringMessageId;

  /// The oldest unread message, which a "new messages" divider precedes.
  final String? unreadDividerMessageId;

  /// The lines over runs of deleted messages, by the id of the message whose
  /// row shows each: in place of the message while the run is folded, and
  /// above it otherwise.
  final Map<String, DeletedRunHeader> deletedRunHeaders;

  /// The members of a run that was just unfolded, whose rows ease in below
  /// its line when they are first built.
  final Set<String> revealedMessageIds;

  /// Folds or unfolds the run whose line the row of the given message shows.
  final ValueChanged<String>? onToggleDeletedRun;

  const MessageList({
    super.key,
    required this.messages,
    required this.replyTargets,
    required this.extentRevision,
    required this.messageRevision,
    required this.readReceiptsByMessageId,
    required this.typingUsers,
    required this.scrollController,
    required this.history,
    required this.rowInputs,
    this.dissolvingMessages = const {},
    this.enteringMessageId,
    this.unreadDividerMessageId,
    this.deletedRunHeaders = const {},
    this.revealedMessageIds = const {},
    this.onToggleDeletedRun,
  });

  @override
  State<MessageList> createState() => MessageListState();
}

class MessageListState extends State<MessageList> implements _SelectableRows {
  MessageRowInputs get _rowInputs => widget.rowInputs;

  HistorySlots get _slots => HistorySlots(widget.messages.length);

  static const int _preloadedScreensCount = 4;
  static const int _maxNewItemsPerFrame = 8;
  static const double _viewportMaterializedCacheScreens = 1;
  static const EdgeInsets _viewportPadding = EdgeInsets.fromLTRB(12, 8, 12, 12);
  static const ScrollPhysics _scrollPhysics = BouncingScrollPhysics(
    parent: AlwaysScrollableScrollPhysics(),
  );

  final HistoryGeometry _geometry = HistoryGeometry();
  final GlobalKey _viewportKey = GlobalKey();
  late final KeyedSubscription _transcriptionChanges;
  final _HistoryExtentEstimator _extentEstimator = _HistoryExtentEstimator();
  // Scroll-driven materialization changes only rebuild the viewport subtree
  // (via this notifier), never the LayoutBuilder/Scrollable above it.
  final ValueNotifier<int> _materializedRevision = ValueNotifier(0);
  final ValueNotifier<bool> _isTypingRowOnScreen = ValueNotifier(true);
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
  String? _geometryUnreadDividerMessageId;
  Map<String, DeletedRunHeader> _geometryDeletedRunHeaders = const {};

  /// The row whose top edge stays where it is on screen through the next
  /// change of the list, and where that edge was, counted from the newest
  /// end; see [_toggleDeletedRun].
  ({String messageId, double topOffset})? _rowKeptInPlace;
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

  /// Replies whose quote was requested while Rust had none; a reply is
  /// dropped once Rust has one. Both sets hold for the timeline instance
  /// of the row inputs' `timelineGeneration` only.
  final Set<String> _replyDetailsRequested = {};

  /// Replies whose quote could not even be requested, which isn't retried.
  final Set<String> _replyDetailsFailed = {};
  static const int _maxRevealAttempts = 3;
  int _revealGeneration = 0;

  /// Flashes the message the user jumped to; see [scrollToMessage].
  final _JumpHighlightController _jumpHighlight = _JumpHighlightController();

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

  /// Like [scrollToMessage] without an animation, for a list that is not
  /// shown until the message is in view. Completes once it is, with false
  /// when something else moved the list meanwhile; null when the message is
  /// not in the list (yet).
  Future<bool>? placeAtMessage(String messageId) {
    if (_messageIndexOf(messageId) < 0 ||
        !widget.scrollController.hasClients ||
        _geometry.itemCount <= 0) {
      return null;
    }
    final generation = ++_revealGeneration;
    return _revealMessage(messageId, generation, animate: false);
  }

  Future<bool> _revealMessage(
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
      // Scroll positions refuse to animate over no time.
      if (animate && attempt == 0 && !Motion.of(context).isReduced) {
        await _animateRevealScroll(target, generation);
        if (!mounted || generation != _revealGeneration) {
          return false;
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
        return false;
      }
    }
    _jumpHighlight.flash(messageId);
    return true;
  }

  /// Shows off the row of [messageId] where it is, without scrolling.
  void flashMessage(String messageId) => _jumpHighlight.flash(messageId);

  /// Leaves the list where the user sent it since; see [abandonReveal].
  void abandonReveal() => _revealGeneration++;

  Future<void> _animateRevealScroll(double target, int generation) async {
    final controller = widget.scrollController;
    final viewportHeight = _effectiveViewportHeight;
    final distance = target - controller.position.pixels;
    // Animating across many screens would lay out every message in between;
    // skipping to a screen away keeps the motion without that cost.
    if (distance.abs() > viewportHeight * 2) {
      controller.jumpTo(target - viewportHeight * distance.sign);
      await SchedulerBinding.instance.endOfFrame;
      if (!mounted ||
          generation != _revealGeneration ||
          !controller.hasClients) {
        return;
      }
    }
    await controller.animateTo(
      target,
      duration: Motion.of(context).medium2,
      curve: Motion.inPlace,
    );
  }

  /// Scrolls the oldest unread message's row, with the divider above it, to
  /// the top of the viewport, or as far as the list goes. Completes with
  /// false when the message is not in the list.
  Future<bool> revealUnreadStart(String messageId) => _settleScrollAt(() {
    final messageIndex = _messageIndexOf(messageId);
    if (messageIndex < 0) {
      return null;
    }
    final rowTop = _geometry.offsetOf(_slots.slotOfMessage(messageIndex) + 1);
    return rowTop - _effectiveViewportHeight;
  });

  /// Where the viewport is, unless it follows the newest message.
  ReadingPosition? get readingPosition {
    if (!widget.scrollController.hasClients || _geometry.itemCount <= 0) {
      return null;
    }
    final pixels = widget.scrollController.position.pixels;
    if (pixels <= 0.5) {
      return null;
    }
    final slot = math.max(
      _geometry.indexAtOffset(pixels),
      HistorySlots.newestMessage,
    );
    final messageIndex = _slots.messageIndexAt(slot);
    if (messageIndex == null) {
      return null;
    }
    return ReadingPosition(
      messageId: widget.messages[messageIndex].id,
      pixelsAboveRow: pixels - _geometry.offsetOf(slot),
    );
  }

  /// Puts the viewport back where [readingPosition] said it was. Completes
  /// with false when its message is not in the list.
  Future<bool> restoreReadingPosition(ReadingPosition position) =>
      _settleScrollAt(() {
        final messageIndex = _messageIndexOf(position.messageId);
        if (messageIndex < 0) {
          return null;
        }
        return _geometry.offsetOf(_slots.slotOfMessage(messageIndex)) +
            position.pixelsAboveRow;
      });

  /// Rows whose top edge the viewport showed while they were the newest row
  /// on screen, as rows taller than it show their edges one at a time.
  final Set<String> _rowTopsSeen = {};

  /// The newest message the viewport shows in full, which is how far the
  /// user has read; null when none is. A row taller than the viewport counts
  /// once its bottom edge shows after its top edge did, see [noteSeenRowTop].
  int? get newestSeenMessageIndex {
    if (!widget.scrollController.hasClients ||
        _geometry.itemCount <= 0 ||
        widget.messages.isEmpty) {
      return null;
    }
    final pixels = math.max(widget.scrollController.position.pixels, 0.0);
    final viewportTop = pixels + _effectiveViewportHeight;
    var slot = math.max(
      _geometry.indexAtOffset(pixels),
      HistorySlots.newestMessage,
    );
    if (_geometry.offsetOf(slot) < pixels - 1) {
      slot++;
    }
    if (_geometry.offsetOf(slot) > viewportTop) {
      return null;
    }
    final messageIndex = _slots.messageIndexAt(slot);
    if (messageIndex == null) {
      return null;
    }
    final showsTop = _geometry.offsetOf(slot + 1) <= viewportTop + 1;
    if (!showsTop && !_rowTopsSeen.contains(widget.messages[messageIndex].id)) {
      return null;
    }
    return messageIndex;
  }

  /// Notes the top edge of the newest row on screen, if shown; only that row
  /// can show it while its bottom edge is still below the viewport.
  void noteSeenRowTop() {
    if (!widget.scrollController.hasClients || _geometry.itemCount <= 0) {
      return;
    }
    final pixels = math.max(widget.scrollController.position.pixels, 0.0);
    final slot = math.max(
      _geometry.indexAtOffset(pixels),
      HistorySlots.newestMessage,
    );
    final messageIndex = _slots.messageIndexAt(slot);
    final showsTop =
        _geometry.offsetOf(slot + 1) <= pixels + _effectiveViewportHeight + 1;
    if (messageIndex != null && showsTop) {
      _rowTopsSeen.add(widget.messages[messageIndex].id);
    }
  }

  /// Jumps to the offset [target] computes, again once the rows around it
  /// got measured, as rows far from the viewport only have estimated extents
  /// until they are laid out.
  Future<bool> _settleScrollAt(double? Function() target) async {
    final controller = widget.scrollController;
    if (!controller.hasClients || _geometry.itemCount <= 0) {
      return false;
    }
    final generation = ++_revealGeneration;
    for (var attempt = 0; attempt < _maxRevealAttempts; attempt++) {
      final offset = target();
      if (offset == null) {
        return attempt > 0;
      }
      final maxScroll = math.max(
        _geometry.estimatedTotalExtent - _effectiveViewportHeight,
        0.0,
      );
      final clamped = offset.clamp(0.0, maxScroll).toDouble();
      if (!controller.hasClients) {
        return false;
      }
      if ((controller.position.pixels - clamped).abs() <= 0.5) {
        return true;
      }
      _geometry.requestWindowRefresh();
      _scheduleViewportMaintenance();
      controller.jumpTo(clamped);
      await SchedulerBinding.instance.endOfFrame;
      if (!mounted || generation != _revealGeneration) {
        return false;
      }
    }
    return true;
  }

  /// Scrolls just far enough to show the whole message, or its top when it
  /// is taller than the viewport, with a little of its neighbours around it.
  /// Completes with false when the message is not in the list.
  Future<bool> bringMessageIntoView(String messageId) => _settleScrollAt(() {
    final messageIndex = _messageIndexOf(messageId);
    if (messageIndex < 0) {
      return null;
    }
    const margin = 24.0;
    final slot = _slots.slotOfMessage(messageIndex);
    final rowBottom = _geometry.offsetOf(slot);
    final rowTop = _geometry.offsetOf(slot + 1);
    final viewportHeight = _effectiveViewportHeight;
    final pixels = widget.scrollController.position.pixels;
    // Offsets grow upwards from the newest message.
    if (rowTop - rowBottom > viewportHeight - 2 * margin ||
        rowTop > pixels + viewportHeight - margin) {
      return rowTop - viewportHeight + margin;
    }
    if (rowBottom < pixels + margin) {
      return rowBottom - margin;
    }
    return pixels;
  });

  double get _effectiveViewportHeight => _viewportHeight > 0
      ? _viewportHeight
      : widget.scrollController.position.viewportDimension;

  /// Whether any part of the message's row is within the viewport.
  bool isMessageOnScreen(String messageId) {
    final messageIndex = _messageIndexOf(messageId);
    if (messageIndex < 0 || !widget.scrollController.hasClients) {
      return false;
    }
    final viewportIndex = _slots.slotOfMessage(messageIndex);
    final pixels = widget.scrollController.position.pixels;
    return _geometry.offsetOf(viewportIndex + 1) > pixels &&
        _geometry.offsetOf(viewportIndex) < pixels + _effectiveViewportHeight;
  }

  /// Keeps the row of the message with [eventId] where it is through the
  /// next layout, as when the list is about to become narrower or wider and
  /// its rows rewrap; the user is looking at that row. Off screen, the
  /// viewport's usual anchor stays in charge.
  void keepEventInPlace(String eventId) {
    final message = _messagesByEventId()[eventId];
    final messageIndex = message == null ? -1 : _messageIndexOf(message.id);
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (messageIndex < 0 || viewport is! RenderHistoryViewport) {
      return;
    }
    viewport.keepVisibleRowInPlace(_slots.slotOfMessage(messageIndex));
  }

  @override
  List<ChatMessage> get messages => widget.messages;

  @override
  ChatMessage? messageAt(Offset globalPosition, {required bool orNearest}) {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (viewport is! RenderHistoryViewport ||
        !viewport.hasSize ||
        widget.messages.isEmpty) {
      return null;
    }
    final y = viewport.globalToLocal(globalPosition).dy;
    var slot = _geometry.indexAtOffset(viewport.scrollOffsetAt(y));
    if (orNearest) {
      slot = slot.clamp(HistorySlots.newestMessage, _slots.pagination - 1);
    }
    final messageIndex = _slots.messageIndexAt(slot);
    return messageIndex == null ? null : widget.messages[messageIndex];
  }

  @override
  void showMessage(String messageId) =>
      unawaited(bringMessageIntoView(messageId));

  int _messageIndexOf(String messageId) =>
      widget.messages.indexWhere((message) => message.id == messageId);

  /// The line the user tapped stays under the pointer while the messages
  /// below it come or go, wherever the list is scrolled to.
  void _toggleDeletedRun(String messageId) {
    final onToggle = widget.onToggleDeletedRun;
    final messageIndex = _messageIndexOf(messageId);
    if (onToggle == null || messageIndex < 0) {
      return;
    }
    final slot = _slots.slotOfMessage(messageIndex);
    _rowKeptInPlace = (
      messageId: messageId,
      topOffset: _geometry.offsetOf(slot + 1),
    );
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (viewport is RenderHistoryViewport) {
      viewport.keepVisibleRowInPlace(slot);
    }
    onToggle(messageId);
    // Nothing is kept for a later change if this one did not come.
    WidgetsBinding.instance.addPostFrameCallback((_) => _rowKeptInPlace = null);
  }

  /// Moves the scroll offset by as much as the top edge of [kept]'s row
  /// moved away from the newest end, before the rows are materialized. Unlike
  /// the viewport's layout anchor this also holds while the list follows the
  /// newest message, which it stops doing for as long as the run is unfolded.
  /// The layout anchor then corrects what the estimates of new rows were off
  /// by.
  void _keepRowInPlace(({String messageId, double topOffset}) kept) {
    final offset = _viewportOffset;
    final messageIndex = _messageIndexOf(kept.messageId);
    if (offset == null || !offset.hasPixels || messageIndex < 0) {
      return;
    }
    final slot = _slots.slotOfMessage(messageIndex);
    final maxPixels = math.max(
      _geometry.estimatedTotalExtent - _effectiveViewportHeight,
      0.0,
    );
    final target =
        (offset.pixels + _geometry.offsetOf(slot + 1) - kept.topOffset).clamp(
          0.0,
          math.max(maxPixels, offset.pixels),
        );
    final correction = target - offset.pixels;
    if (correction.abs() > 0.5) {
      offset.correctBy(correction);
      _geometry.pendingLayoutCorrection += correction;
      _refreshVisibleRange(notify: false);
    }
  }

  /// The scroll offset that reveals the message, or null when it is already
  /// fully visible or no longer in the list.
  double? _revealOffsetOf(String messageId) {
    final messageIndex = _messageIndexOf(messageId);
    if (messageIndex < 0) {
      return null;
    }
    final viewportIndex = _slots.slotOfMessage(messageIndex);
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
    _transcriptionChanges = MessageAudioTranscriptionRepository.instance
        .watchEveryKey(_handleTranscriptionLayoutChanged);
  }

  @override
  void didUpdateWidget(covariant MessageList oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldRowInputs = oldWidget.rowInputs;
    if (oldRowInputs.timelineGeneration != _rowInputs.timelineGeneration) {
      _replyDetailsRequested.clear();
      _replyDetailsFailed.clear();
    }
    // Per-message inputs (the message itself, grouping, reply target, read
    // receipts) are compared individually in [_reuseCachedItem].
    if (oldRowInputs != _rowInputs) {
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
    _transcriptionChanges.cancel();
    _geometry.dispose();
    _materializedRevision.dispose();
    _isTypingRowOnScreen.dispose();
    _jumpHighlight.dispose();
    super.dispose();
  }

  void _handleTranscriptionLayoutChanged(String transcriptionKey) {
    if (!mounted) {
      return;
    }

    for (final message in widget.messages) {
      final audioSource = message.audio?.source;
      if (audioSource == null) {
        continue;
      }

      final key = MessageAudioRepository.instance.buildKey(
        _rowInputs.roomId,
        audioSource,
      );
      if (key != transcriptionKey) {
        continue;
      }

      final messageIndex = widget.messages.indexOf(message);
      if (messageIndex < 0) {
        return;
      }

      _geometry.invalidateMeasuredExtent(_slots.slotOfMessage(messageIndex));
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
        widget.history.isLoading ||
        !widget.history.hasMore ||
        widget.history.hasFailed;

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
          chatFontScale: _rowInputs.chatFontScale,
        );
        final messageTextStyles = MessageTextStyles.fromContext(
          context,
          _rowInputs.chatFontScale,
        );
        final dataToken = Object.hash(
          widget.extentRevision,
          _readReceiptLayoutFingerprint(),
          widget.unreadDividerMessageId,
        );
        final messagesChanged =
            _geometryMessagesRevision != widget.messageRevision;
        final rowKeptInPlace = messagesChanged ? _rowKeptInPlace : null;
        if (messagesChanged) {
          _rowKeptInPlace = null;
        }
        final bottomAnchor = messagesChanged && rowKeptInPlace == null
            ? _captureBottomAnchor()
            : null;
        final relayoutAnchor =
            _geometry.resetToken != _extentEstimator.layoutFingerprint
            ? _captureRelayoutAnchor()
            : null;
        _syncStableNewestMessageCount(messagesChanged);
        _geometry.configure(
          itemCount: _slots.count,
          resetToken: _extentEstimator.layoutFingerprint,
          dataToken: dataToken,
          estimateToken: Object.hash(
            showHistoryStatus,
            widget.history.isLoading,
            widget.history.hasFailed,
            widget.history.onOpenPredecessor != null,
            widget.typingUsers.length,
          ),
          stableItemCount:
              HistorySlots.newestMessage + _stableNewestMessageCount,
          estimateExtent: (index) =>
              _estimateExtentForIndex(index, showHistoryStatus),
          previousIndexOf: _previousViewportIndexOf,
        );
        if (relayoutAnchor != null) {
          _keepPositionOnRelayout(relayoutAnchor);
        }
        if (bottomAnchor != null) {
          _keepPositionOnNewerInsertions(bottomAnchor);
        }
        if (rowKeptInPlace != null) {
          _keepRowInPlace(rowKeptInPlace);
        }
        if (messagesChanged || _geometryDataToken != dataToken) {
          _syncGeometryMessagesSnapshot(dataToken);
        }

        return Scrollable(
          controller: widget.scrollController,
          axisDirection: AxisDirection.up,
          physics: _scrollPhysics,
          viewportBuilder: (context, offset) => _RangeSelectionGestures(
            selection: _rowInputs.selection,
            scrollController: widget.scrollController,
            rows: this,
            child: ListenableBuilder(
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
        (_rowInputs.focusedEventId == null && offset.pixels <= 0.5)) {
      return null;
    }
    final viewportIndex = math.max(
      _geometry.indexAtOffset(offset.pixels),
      HistorySlots.newestMessage,
    );
    final messageIndex = HistorySlots(previous.length)
        .messageIndexAt(viewportIndex);
    if (messageIndex == null) {
      return null;
    }
    return _BottomAnchor(
      messageId: previous[messageIndex].id,
      offset: _geometry.offsetOf(viewportIndex),
    );
  }

  /// The row at the viewport's anchor line and its offset, taken before a
  /// layout change (another width or text scale) drops every measured row
  /// height.
  ({int index, double offset})? _captureRelayoutAnchor() {
    final offset = _viewportOffset;
    if (offset == null ||
        !offset.hasPixels ||
        _geometry.itemCount <= 0 ||
        (_rowInputs.focusedEventId == null && offset.pixels <= 0.5)) {
      return null;
    }
    final index = _geometry.indexAtOffset(
      offset.pixels + _viewportHeight * (1 - historyAnchorFromTop),
    );
    return (index: index, offset: _geometry.offsetOf(index));
  }

  /// Once the measured heights are gone, the rows below the anchor row are
  /// estimated anew, and the unchanged scroll offset would point somewhere
  /// else: the rows around it would be materialized instead of those on
  /// screen, leaving the viewport's layout anchor nothing to hold on to. The
  /// offset follows the anchor row before the rows are materialized, and the
  /// layout anchor corrects the estimates once they are measured.
  void _keepPositionOnRelayout(({int index, double offset}) anchor) {
    final offset = _viewportOffset;
    if (offset == null || anchor.index >= _geometry.itemCount) {
      return;
    }
    final correction = math.max(
      _geometry.offsetOf(anchor.index) - anchor.offset,
      -offset.pixels,
    );
    if (correction.abs() <= 0.5) {
      return;
    }
    offset.correctBy(correction);
    _geometry.pendingLayoutCorrection += correction;
    _refreshVisibleRange(notify: false);
  }

  /// Scroll offsets count from the newest message, so messages added below
  /// the viewport push everything else up: at the newest end, or into a gap,
  /// as when a timeline rebuilt after reconnecting loads the messages missed
  /// meanwhile. Unless the viewport follows the newest message (see
  /// [RenderHistoryViewport.followsNewest]), the offset moves along before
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
    final viewportIndex = _slots.slotOfMessage(messageIndex);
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
    _geometryUnreadDividerMessageId = widget.unreadDividerMessageId;
    _geometryDeletedRunHeaders = widget.deletedRunHeaders;
    _geometryMessagesRevision = widget.messageRevision;
    _geometryDataToken = dataToken;
  }

  /// Maps a viewport index of the current list to the index the same row had
  /// in the list the geometry was last configured with, or `null` when the row
  /// is new or its content changed and must be measured again.
  int? _previousViewportIndexOf(int index) {
    final previousMessages = _geometryMessagesSnapshot;
    final previousSlots = HistorySlots(previousMessages.length);
    final int messageIndex;
    switch (_slots.kindOf(index)) {
      case HistorySlotKind.bottomPadding || HistorySlotKind.typing:
        return index;
      case HistorySlotKind.pagination:
        return previousSlots.pagination;
      case HistorySlotKind.topPadding:
        return previousSlots.topPadding;
      case HistorySlotKind.message:
        final shownIndex = _slots.messageIndexAt(index);
        if (shownIndex == null) {
          return null;
        }
        messageIndex = shownIndex;
    }
    final messages = widget.messages;
    final message = messages[messageIndex];
    final previousMessageIndex = _geometryMessageIndexById[message.id];
    // A crumbling row starts out exactly as tall as the message it replaces.
    if (previousMessageIndex == null ||
        (!identical(previousMessages[previousMessageIndex], message) &&
            !widget.dissolvingMessages.containsKey(message.id))) {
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
    if ((message.id == widget.unreadDividerMessageId) !=
        (message.id == _geometryUnreadDividerMessageId)) {
      return null;
    }
    // Folded, the run's line stands in for the message; unfolded, above it.
    if (widget.deletedRunHeaders[message.id]?.isExpanded !=
        _geometryDeletedRunHeaders[message.id]?.isExpanded) {
      return null;
    }
    return previousSlots.slotOfMessage(previousMessageIndex);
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
    MessageTextStyles messageTextStyles,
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
    MessageTextStyles messageTextStyles,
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

    return HistoryViewport(
      key: _viewportKey,
      offset: offset,
      geometry: _geometry,
      cacheExtent: _materializedCacheExtent,
      followsNewest: _rowInputs.focusedEventId == null,
      children: children,
    );
  }

  /// Reuses cached items and inflates the rest. Rows that are on screen or
  /// were mounted in the previous build are always inflated, so a row can
  /// never disappear for a frame. Only rows that are both off screen and not
  /// yet mounted (the look-ahead cache) are subject to the
  /// [_maxNewItemsPerFrame] budget, nearest to the viewport first; skipped
  /// rows are picked up on the next frame.
  List<HistoryViewportItem> _materializeChildren(
    bool showHistoryStatus,
    double maxBubbleWidth,
    MessageTextStyles messageTextStyles,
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

    final reusable = <int, HistoryViewportItem>{};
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

    final children = <HistoryViewportItem>[];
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

  HistoryViewportItem? _reuseCachedItem(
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
          dissolve: widget.dissolvingMessages[metrics.message.id],
        )) {
      return null;
    }
    if (cached.item.index == index) {
      return cached.item;
    }
    // Only the viewport index moved (e.g. a message was appended below):
    // re-wrap the identical child so its subtree is skipped by the framework.
    final rewrapped = HistoryViewportItem(
      key: key,
      index: index,
      isResizing: cached.item.isResizing,
      child: cached.item.child,
    );
    _itemCache[key] = _CachedHistoryItem(
      item: rewrapped,
      metrics: cached.metrics,
      repliedToMessage: cached.repliedToMessage,
      replyDetails: cached.replyDetails,
      readReceipts: cached.readReceipts,
      dissolve: cached.dissolve,
    );
    return rewrapped;
  }

  HistoryViewportItem _buildViewportItem(
    int index,
    bool showHistoryStatus,
    double maxBubbleWidth,
    MessageTextStyles messageTextStyles,
    _MessageMetrics? metrics,
  ) {
    final dissolve = metrics == null
        ? null
        : widget.dissolvingMessages[metrics.message.id];
    final item = HistoryViewportItem(
      key: _viewportItemKey(index, showHistoryStatus, metrics?.message),
      index: index,
      isResizing: dissolve != null || metrics?.regroupedBy != null,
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
        dissolve: dissolve,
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
    return switch (_slots.kindOf(index)) {
      HistorySlotKind.bottomPadding => const ValueKey('history-bottom-padding'),
      HistorySlotKind.typing => const ValueKey('history-typing'),
      HistorySlotKind.pagination => const ValueKey('history-pagination'),
      HistorySlotKind.topPadding => const ValueKey('history-top-padding'),
      HistorySlotKind.message => ValueKey('history-item-$index'),
    };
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
    _isTypingRowOnScreen.value =
        _geometry.indexAtOffset(pixels) <= HistorySlots.typing;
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

  double _estimateExtentForIndex(int index, bool showHistoryStatus) {
    switch (_slots.kindOf(index)) {
      case HistorySlotKind.bottomPadding:
        return _viewportPadding.bottom;
      case HistorySlotKind.typing:
        return _extentEstimator.typingIndicatorExtent(widget.typingUsers);
      case HistorySlotKind.pagination:
        if (!showHistoryStatus) {
          return 0;
        }
        return _extentEstimator.historyPaginationExtent(
          isLoading: widget.history.isLoading,
          hasFailed: widget.history.hasFailed && widget.history.hasMore,
          hasPredecessor: widget.history.onOpenPredecessor != null,
        );
      case HistorySlotKind.topPadding:
        return _viewportPadding.top;
      case HistorySlotKind.message:
        break;
    }

    final messageMetrics = _messageMetricsForViewportIndex(index);
    if (messageMetrics == null) {
      return 56;
    }

    final separatorsExtent =
        (messageMetrics.daySeparatorLabel == null
            ? 0.0
            : _extentEstimator.daySeparatorExtent) +
        (messageMetrics.startsUnread
            ? _extentEstimator.unreadDividerExtent
            : 0.0);
    if (messageMetrics.deletedRun case final run?) {
      return separatorsExtent +
          _extentEstimator.deletedRunHeaderExtent(run) +
          (run.isExpanded
              ? _extentEstimator.systemMessageExtent(messageMetrics.message)
              : 0.0);
    }
    if (messageMetrics.message.isSystem) {
      return separatorsExtent +
          _extentEstimator.systemMessageExtent(messageMetrics.message);
    }

    return separatorsExtent +
        _extentEstimator.messageBubbleExtent(
          roomId: _rowInputs.roomId,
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
              _rowInputs.actions.canOpenThreads &&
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
    final generation = _rowInputs.timelineGeneration;
    bool isStale() => !mounted || generation != _rowInputs.timelineGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (isStale()) {
        return;
      }
      // A timeline that does not hold the reply yet shows it as awaiting the
      // timeline until it does, which asks again.
      _rowInputs.actions
          .fetchReplyDetails(eventId)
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
    MessageTextStyles messageTextStyles,
    _MessageMetrics? precomputedMessageMetrics,
  ) {
    switch (_slots.kindOf(index)) {
      case HistorySlotKind.bottomPadding:
        return SizedBox(height: _viewportPadding.bottom);
      case HistorySlotKind.typing:
        return Padding(
          padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
          child: _TypingIndicator(
            typingUsers: widget.typingUsers,
            chatFontScale: _rowInputs.chatFontScale,
            isOnScreen: _isTypingRowOnScreen,
          ),
        );
      case HistorySlotKind.pagination:
        if (!showHistoryStatus) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
          child: _HistoryPaginationIndicator(
            isLoading: widget.history.isLoading,
            hasFailed: widget.history.hasFailed && widget.history.hasMore,
            onRetry: widget.history.onRetry,
            onOpenPredecessor: widget.history.onOpenPredecessor,
            isThread: _rowInputs.threadRootEventId != null,
            chatFontScale: _rowInputs.chatFontScale,
          ),
        );
      case HistorySlotKind.topPadding:
        return SizedBox(height: _viewportPadding.top);
      case HistorySlotKind.message:
        break;
    }

    final messageMetrics =
        precomputedMessageMetrics ?? _messageMetricsForViewportIndex(index);
    if (messageMetrics == null) {
      return const SizedBox.shrink();
    }

    final message = messageMetrics.message;
    final repliedToMessage = _repliedToMessage(message);
    final daySeparatorLabel = messageMetrics.daySeparatorLabel;
    final dissolve = widget.dissolvingMessages[message.id];
    final dissolveCaptures = _rowInputs.dissolveCaptures;
    final deletedRun = messageMetrics.deletedRun;
    final Widget? deletedRunLine = deletedRun == null
        ? null
        : _DeletedRunLine(
            key: ValueKey('deleted-run-${message.id}'),
            header: deletedRun,
            textStyle: messageTextStyles.systemStyle,
            onToggle: () => _toggleDeletedRun(message.id),
          );
    final Widget messageRow;
    if (dissolve != null) {
      messageRow = _DissolvingRow(
        key: ValueKey('dissolving-${message.id}'),
        dissolve: dissolve,
        onFinished: () => _rowInputs.actions.finishDissolving(message.id),
        child: !dissolve.leavesNote
            ? const SizedBox.shrink()
            : _SystemTimelineEvent(
                message: message,
                textStyle: messageTextStyles.systemStyle,
              ),
      );
    } else if (deletedRunLine != null) {
      // The same column either way, so the line keeps its state as the run
      // unfolds.
      messageRow = Column(
        key: ValueKey('deleted-run-row-${message.id}'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          deletedRunLine,
          if (deletedRun!.isExpanded)
            _SystemTimelineEvent(
              message: message,
              textStyle: messageTextStyles.systemStyle,
            ),
        ],
      );
    } else if (message.isSystem || dissolveCaptures == null) {
      messageRow = _buildMessageRow(
        message,
        messageMetrics,
        repliedToMessage,
        maxBubbleWidth,
        messageTextStyles,
      );
    } else {
      messageRow = _DissolveCaptureBoundary(
        messageId: message.id,
        captures: dissolveCaptures,
        child: _buildMessageRow(
          message,
          messageMetrics,
          repliedToMessage,
          maxBubbleWidth,
          messageTextStyles,
        ),
      );
    }
    final Widget? daySeparator = daySeparatorLabel == null
        ? null
        : _DaySeparator(
            label: daySeparatorLabel,
            textStyle: messageTextStyles.daySeparatorStyle,
          );
    // Always there, so the row is not rebuilt from scratch and still knows
    // its height when a neighbour's crumbling starts resizing it, and keeps
    // the text selected in it when the unread divider above it goes away.
    return _HeightTransition(
      transition: messageMetrics.regroupedBy?.progress,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: _viewportPadding.left),
        child: MessageRowEntrance(
          enters:
              message.id == widget.enteringMessageId ||
              widget.revealedMessageIds.contains(message.id),
          descends: widget.revealedMessageIds.contains(message.id),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (daySeparator != null)
                messageMetrics.daySeparatorLeaves && dissolve != null
                    ? _HeightTransition(
                        transition: dissolve.progress,
                        collapses: true,
                        child: daySeparator,
                      )
                    : daySeparator,
              if (messageMetrics.startsUnread)
                _UnreadDivider(textStyle: messageTextStyles.daySeparatorStyle),
              messageRow,
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMessageRow(
    ChatMessage message,
    _MessageMetrics messageMetrics,
    ChatMessage? repliedToMessage,
    double maxBubbleWidth,
    MessageTextStyles messageTextStyles,
  ) {
    if (message.content case CallContent(:final call)) {
      return MessageCallTile(
        key: ValueKey('call-${message.id}'),
        roomId: _rowInputs.roomId,
        message: message,
        call: call,
        textStyle: messageTextStyles.systemStyle,
      );
    }
    return message.isSystem
        ? _SystemTimelineEvent(
            message: message,
            textStyle: messageTextStyles.systemStyle,
          )
        : _SelectableMessageRow(
            key: ValueKey('selectable-${message.id}'),
            message: message,
            selection: _rowInputs.selection,
            jumpHighlight: _jumpHighlight,
            previousRowMessageId: messageMetrics.highlightJoinsPreviousId,
            nextRowMessageId: messageMetrics.highlightJoinsNextId,
            rows: this,
            child: SwipeToReply(
              key: ValueKey('swipe-to-reply-${message.id}'),
              enabled: message.eventId != null,
              onReply: () => _rowInputs.actions.reply(message),
              child: MessageBubble(
                roomId: _rowInputs.roomId,
                message: message,
                maxBubbleWidth: maxBubbleWidth,
                textStyles: messageTextStyles,
                chatFontScale: _rowInputs.chatFontScale,
                showSenderName: messageMetrics.isFirstInGroup,
                showAvatar: !message.isMe && messageMetrics.isFirstInGroup,
                isFirstInGroup: messageMetrics.isFirstInGroup,
                isLastInGroup: messageMetrics.isLastInGroup,
                repliedToMessage: repliedToMessage,
                replyDetails: _replyDetails(message),
                readReceipts:
                    widget.readReceiptsByMessageId[message.id] ?? const [],
                actions: _rowInputs.actions,
              ),
            ),
          );
  }

  _MessageMetrics? _messageMetricsForViewportIndex(int index) {
    final messageIndex = _slots.messageIndexAt(index);
    if (messageIndex == null) {
      return null;
    }

    final message = widget.messages[messageIndex];
    final previousMessage = messageIndex > 0
        ? widget.messages[messageIndex - 1]
        : null;
    final nextMessage = messageIndex < widget.messages.length - 1
        ? widget.messages[messageIndex + 1]
        : null;
    // A hidden deleted message shrinking away is about to leave the list, so
    // its neighbours group as they will without it.
    final nextGroupMessage = _groupNeighbour(messageIndex, 1);
    final isFirstInGroup = _breaksGroup(
      message,
      _groupNeighbour(messageIndex, -1),
    );
    final isLastInGroup = _breaksGroup(message, nextGroupMessage);
    final startsNewDay =
        previousMessage == null ||
        !isSameLocalDay(previousMessage.timestamp, message.timestamp);
    final dissolve = widget.dissolvingMessages[message.id];
    // A day separator or a system event between two rows sits outside both
    // selection highlights, so it splits them into separate blocks.
    final nextStartsNewDay =
        nextMessage != null &&
        !isSameLocalDay(message.timestamp, nextMessage.timestamp);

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
      daySeparatorLeaves:
          startsNewDay &&
          dissolve != null &&
          !dissolve.leavesNote &&
          (nextGroupMessage == null ||
              !isSameLocalDay(message.timestamp, nextGroupMessage.timestamp)),
      regroupedBy:
          _regroupedBy(message, previousMessage, isFirstInGroup) ??
          _regroupedBy(message, nextMessage, isLastInGroup),
      startsUnread: message.id == widget.unreadDividerMessageId,
      deletedRun: widget.deletedRunHeaders[message.id],
    );
  }

  static bool _breaksGroup(ChatMessage message, ChatMessage? neighbour) =>
      neighbour == null ||
      neighbour.isSystem ||
      neighbour.senderId != message.senderId;

  /// The crumbling of [neighbour] when it turns [message] from grouping with
  /// it to not, or the other way round, which changes the height of
  /// [message]'s row.
  MessageDissolve? _regroupedBy(
    ChatMessage message,
    ChatMessage? neighbour,
    bool breaksGroup,
  ) {
    final dissolve = neighbour == null
        ? null
        : widget.dissolvingMessages[neighbour.id];
    if (dissolve == null) {
      return null;
    }
    // Only messages that were shown crumble, so it was one before.
    final brokeGroup = neighbour!.senderId != message.senderId;
    return brokeGroup == breaksGroup ? null : dissolve;
  }

  ChatMessage? _groupNeighbour(int messageIndex, int step) {
    final messages = widget.messages;
    for (
      var index = messageIndex + step;
      index >= 0 && index < messages.length;
      index += step
    ) {
      final message = messages[index];
      if (widget.dissolvingMessages[message.id]?.leavesNote != false) {
        return message;
      }
    }
    return null;
  }

  void _preloadVisibleAudioMessages() {
    if (_visibleFirstIndex > _visibleLastIndex || _geometry.itemCount <= 0) {
      return;
    }

    final repository = MessageAudioRepository.instance;
    final firstIndex = _visibleFirstIndex.clamp(0, _geometry.itemCount - 1);
    final lastIndex = _visibleLastIndex.clamp(
      firstIndex,
      _geometry.itemCount - 1,
    );
    for (var index = firstIndex; index <= lastIndex; index++) {
      final message = _messageMetricsForViewportIndex(index)?.message;
      if (message == null || message.content is! AudioContent) {
        continue;
      }
      repository.preload(roomId: _rowInputs.roomId, message: message);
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

  /// Whether the day separator goes along with this message as it shrinks
  /// away, being the last one of its day.
  final bool daySeparatorLeaves;

  /// The crumbling of a neighbour that changes this message's grouping, and
  /// so its height, which follows along.
  final MessageDissolve? regroupedBy;

  /// Whether this is the oldest unread message, which the "new messages"
  /// divider precedes.
  final bool startsUnread;

  /// The line of the run of deleted messages this row shows, if any.
  final DeletedRunHeader? deletedRun;

  const _MessageMetrics({
    required this.message,
    required this.isFirstInGroup,
    required this.isLastInGroup,
    required this.highlightJoinsPreviousId,
    required this.highlightJoinsNextId,
    required this.daySeparatorLabel,
    required this.daySeparatorLeaves,
    required this.regroupedBy,
    required this.startsUnread,
    required this.deletedRun,
  });
}

/// A scroll position that survives the list, kept by the message whose row
/// is at the bottom edge of the viewport.
class ReadingPosition {
  final String messageId;

  /// How far the viewport's bottom edge is above that row's bottom edge.
  final double pixelsAboveRow;

  const ReadingPosition({
    required this.messageId,
    required this.pixelsAboveRow,
  });
}

class _BottomAnchor {
  final String messageId;

  /// Of the message's bottom edge, counted from the newest end.
  final double offset;

  const _BottomAnchor({required this.messageId, required this.offset});
}

/// A materialized message row together with the inputs it was built from, so
/// the widget can be reused verbatim while those inputs stay unchanged.
class _CachedHistoryItem {
  final HistoryViewportItem item;
  final _MessageMetrics metrics;
  final ChatMessage? repliedToMessage;
  final ChatReplyDetails? replyDetails;
  final List<ReadReceiptUser> readReceipts;
  final MessageDissolve? dissolve;

  const _CachedHistoryItem({
    required this.item,
    required this.metrics,
    required this.repliedToMessage,
    required this.replyDetails,
    required this.readReceipts,
    required this.dissolve,
  });

  bool matches({
    required _MessageMetrics metrics,
    required ChatMessage? repliedToMessage,
    required ChatReplyDetails? replyDetails,
    required List<ReadReceiptUser> readReceipts,
    required MessageDissolve? dissolve,
  }) {
    return identical(this.metrics.message, metrics.message) &&
        identical(this.dissolve, dissolve) &&
        this.metrics.isFirstInGroup == metrics.isFirstInGroup &&
        this.metrics.isLastInGroup == metrics.isLastInGroup &&
        this.metrics.daySeparatorLabel == metrics.daySeparatorLabel &&
        this.metrics.daySeparatorLeaves == metrics.daySeparatorLeaves &&
        this.metrics.startsUnread == metrics.startsUnread &&
        this.metrics.deletedRun == metrics.deletedRun &&
        identical(this.metrics.regroupedBy, metrics.regroupedBy) &&
        identical(this.repliedToMessage, repliedToMessage) &&
        identical(this.replyDetails, replyDetails) &&
        _sameReadReceipts(this.readReceipts, readReceipts);
  }

  static bool _sameReadReceipts(
    List<ReadReceiptUser> a,
    List<ReadReceiptUser> b,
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
          a[i].avatarUrl != b[i].avatarUrl ||
          a[i].isSoleOtherMember != b[i].isSoleOtherMember ||
          a[i].readAt != b[i].readAt) {
        return false;
      }
    }
    return true;
  }
}

/// A chat history of [messages] whose thread summaries open threads with
/// [onOpenThread]; every call hands the list new row actions.
@visibleForTesting
Widget messageListForTesting({
  required List<ChatMessage> messages,
  required ScrollController scrollController,
  required MessageSelectionController selection,
  required ValueChanged<String> onOpenThread,
  String? unreadDividerMessageId,
  List<String> typingUsers = const [],
  double chatFontScale = 1,
}) {
  return MessageList(
    unreadDividerMessageId: unreadDividerMessageId,
    messages: messages,
    replyTargets: messages,
    extentRevision: 0,
    messageRevision: 0,
    readReceiptsByMessageId: const {},
    typingUsers: typingUsers,
    scrollController: scrollController,
    history: (
      isLoading: false,
      hasMore: false,
      hasFailed: false,
      onRetry: _ignore,
      onOpenPredecessor: null,
    ),
    rowInputs: (
      roomId: '!room:localhost',
      threadRootEventId: null,
      focusedEventId: null,
      chatFontScale: chatFontScale,
      timelineGeneration: 0,
      interactionRevision: 0,
      selection: selection,
      dissolveCaptures: null,
      actions: _ThreadOpeningRowActions(onOpenThread),
    ),
  );
}

void _ignore() {}

class _ThreadOpeningRowActions implements MessageRowActions {
  final ValueChanged<String> onOpenThread;

  _ThreadOpeningRowActions(this.onOpenThread);

  @override
  bool get canOpenThreads => true;

  @override
  bool get canReplyPrivately => false;

  @override
  void openThread(String rootEventId) => onOpenThread(rootEventId);

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => true;

  @override
  bool isReactionTogglePending(String eventId, String key) => false;

  @override
  void endPoll(String pollEventId) {}

  @override
  void finishDissolving(String messageId) {}

  @override
  void jumpToEvent(String eventId) {}

  @override
  void mention(ChatMessage message) {}

  @override
  void openImage(ChatMessage message) {}

  @override
  void openUserProfile(ChatMessage message) {}

  @override
  void openUserProfileByUserId(String userId) {}

  @override
  void reply(ChatMessage message, {String? quotedText}) {}

  @override
  Future<void> resolveUnsentMessage(
    ChatMessage message,
    UnsentMessageAction action,
  ) async {}

  @override
  Future<void> runMenuAction(
    ChatMessage message,
    MessageMenuAction action,
  ) async {}

  @override
  void toggleReaction(String eventId, String key, {String? shortcode}) {}

  @override
  ValueListenable<List<ChatMessageReaction>?> watchReactions(
    ChatMessage message,
  ) => ValueNotifier(message.reactions);

  @override
  ValueListenable<ChatPoll?> watchPoll(ChatMessage message) =>
      ValueNotifier(message.poll);

  @override
  void votePoll(String pollEventId, List<String> answerIds) {}
}
