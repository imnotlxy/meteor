/// Loading older and newer messages of a timeline as the user scrolls.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/history_pagination_backoff.dart';
import 'package:meteor/services/native/native_timeline.dart';

/// Where the message list is scrolled, as far as paginating it is concerned.
class TimelineViewport {
  final ScrollMetrics metrics;
  final int messageCount;

  /// Whether the user is dragging or flinging the list right now.
  final bool isUserScrolling;

  const TimelineViewport({
    required this.metrics,
    required this.messageCount,
    required this.isUserScrolling,
  });
}

/// Paginates the timeline a chat room shows, independently of any widget.
///
/// Keeps a backlog of older messages loaded ahead of the user, growing it as
/// they keep reading back, fills a viewport the loaded messages leave empty,
/// and backs off after failures until a retry, the backoff's expiry or a
/// recovered sync. A focused timeline also loads newer messages ahead of the
/// user and gives way to the live timeline once they caught up with it.
///
/// Results of a timeline that is no longer shown are dropped, as are those
/// arriving after [dispose].
class TimelinePaginationController extends ChangeNotifier {
  static const int _defaultPreviousMessagesPageSize = 80;
  static const int _expandedPreviousMessagesPageSize = 100;
  static const int _viewportFillPreviousMessagesPageLimit = 4;
  static const int _newerMessagesPageSize = 40;
  static const double _newerMessagesPrefetchViewportFraction = 1.5;
  static const int _initialPreviousMessagesTargetBacklog = 120;
  static const int _maxPreviousMessagesTargetBacklog = 1024;
  static const double _previousMessagesHighWatermarkMultiplier = 1.5;
  static const double _historyBoundaryViewportFraction = 0.25;
  static const Duration _previousMessagesBacklogGrowthCooldown = Duration(
    seconds: 4,
  );

  TimelinePaginationController({
    required this._readViewport,
    required this._onPreviousPageFailed,
    required this._onNewerPageFailed,
    required this._onCaughtUpWithLive,
    void Function(VoidCallback callback)? afterLayout,
  }) : _afterLayout = afterLayout ?? _afterNextFrame;

  /// Returns `null` while there is nothing to scroll, e.g. before the list is
  /// laid out or while the timeline is still loading.
  final TimelineViewport? Function() _readViewport;
  final void Function(Object error) _onPreviousPageFailed;
  final void Function(Object error) _onNewerPageFailed;
  final VoidCallback _onCaughtUpWithLive;
  final void Function(VoidCallback callback) _afterLayout;

  static void _afterNextFrame(VoidCallback callback) {
    WidgetsBinding.instance.addPostFrameCallback((_) => callback());
  }

  late ChatTimelineSource _timeline;
  bool _isFocused = false;
  bool _isDisposed = false;
  bool _hasMoreNewerMessages = false;
  bool _isLoadingNewerMessages = false;
  final HistoryPaginationBackoff _newerMessagesBackoff =
      HistoryPaginationBackoff();
  bool _isLoadingPreviousMessages = false;
  bool _hasMorePreviousMessages = true;
  bool _hasPreviousMessagesLoadFailed = false;
  final HistoryPaginationBackoff _previousMessagesBackoff =
      HistoryPaginationBackoff();
  Timer? _previousMessagesRetryTimer;
  int _viewportFillPreviousMessagesPageCount = 0;
  int _previousMessagesTargetBacklog = _initialPreviousMessagesTargetBacklog;
  bool _isFillingPreviousMessagesBacklog = false;
  bool _queuedPreviousMessagesLoad = false;
  DateTime? _lastPreviousMessagesBacklogGrowthAt;

  bool get isLoadingPreviousMessages => _isLoadingPreviousMessages;
  bool get hasMorePreviousMessages => _hasMorePreviousMessages;
  bool get hasPreviousMessagesLoadFailed => _hasPreviousMessagesLoadFailed;

  /// Starts over for [timeline], which is shown from now on. Pagination
  /// results of the previous timeline are dropped once it is no longer shown,
  /// so its in-flight state would otherwise block loading.
  void reset(ChatTimelineSource timeline, {required bool isFocused}) {
    _timeline = timeline;
    _isFocused = isFocused;
    _clearPreviousMessagesLoadFailure();
    _isLoadingPreviousMessages = false;
    _queuedPreviousMessagesLoad = false;
    _hasMorePreviousMessages = true;
    _isFillingPreviousMessagesBacklog = false;
    _viewportFillPreviousMessagesPageCount = 0;
    _previousMessagesTargetBacklog = _initialPreviousMessagesTargetBacklog;
    _hasMoreNewerMessages = isFocused;
    _isLoadingNewerMessages = false;
    _newerMessagesBackoff.reset();
  }

  /// A rebuilt timeline shows the history it carried over above a gap it
  /// could not load yet. Paginating loads it, so a start of the room learnt
  /// earlier must not stop that, and the failure shows like a failed page,
  /// with its retry button. Rust tries again on its own once sync recovers.
  void onHistoryGap({required bool filled, required bool reachedStart}) {
    if (!filled) {
      _hasMorePreviousMessages = true;
      _hasPreviousMessagesLoadFailed = true;
      _isFillingPreviousMessagesBacklog = false;
      notifyListeners();
      return;
    }
    _clearPreviousMessagesLoadFailure();
    _hasMorePreviousMessages = !reachedStart;
    notifyListeners();
    _afterLayout(() {
      if (!_isDisposed) {
        _resumePreviousMessagesPrefetch();
      }
    });
  }

  void onSyncRecovered() {
    if (_previousMessagesBackoff.hasFailed) {
      _previousMessagesBackoff.reset();
      _resumePreviousMessagesPrefetch();
    }
  }

  void _onPreviousMessagesLoaded(
    ChatTimelineSource timeline, {
    required bool success,
    required bool reachedStart,
    Object? error,
  }) {
    if (_isDisposed || !identical(timeline, _timeline)) {
      return;
    }

    final shouldContinueBacklogFill =
        success &&
        !reachedStart &&
        (_queuedPreviousMessagesLoad || _isFillingPreviousMessagesBacklog);
    _queuedPreviousMessagesLoad = false;

    if (success) {
      _clearPreviousMessagesLoadFailure();
    } else {
      _schedulePreviousMessagesRetry();
    }
    _isLoadingPreviousMessages = false;
    _hasPreviousMessagesLoadFailed = !success;
    if (success && reachedStart) {
      _hasMorePreviousMessages = false;
      _isFillingPreviousMessagesBacklog = false;
    }
    notifyListeners();
    if (success) {
      _afterLayout(() {
        if (!_isDisposed) {
          _loadPreviousMessagesIfViewportUnderfilled();
          if (shouldContinueBacklogFill) {
            _ensurePreviousMessagesBacklog(fillToHighWatermark: true);
          }
        }
      });
      return;
    }

    _isFillingPreviousMessagesBacklog = false;
    _onPreviousPageFailed(error ?? 'Unknown error');
  }

  /// Holds back automatic pagination after a failure and resumes it once the
  /// backoff expires, unless sync recovers first.
  void _schedulePreviousMessagesRetry() {
    final retryDelay = _previousMessagesBackoff.recordFailure();
    _previousMessagesRetryTimer?.cancel();
    _previousMessagesRetryTimer = Timer(
      retryDelay,
      _resumePreviousMessagesPrefetch,
    );
  }

  void _clearPreviousMessagesLoadFailure() {
    _previousMessagesBackoff.reset();
    _previousMessagesRetryTimer?.cancel();
    _previousMessagesRetryTimer = null;
    _hasPreviousMessagesLoadFailed = false;
  }

  void _resumePreviousMessagesPrefetch() {
    _previousMessagesRetryTimer?.cancel();
    _previousMessagesRetryTimer = null;
    if (_isDisposed) {
      return;
    }
    loadPreviousMessagesIfNeeded();
  }

  /// Loads older messages if the viewport is not filled yet or the backlog
  /// ahead of it is short.
  void loadPreviousMessagesIfNeeded() {
    _loadPreviousMessagesIfViewportUnderfilled();
    _ensurePreviousMessagesBacklog(fillToHighWatermark: true);
  }

  void retryPreviousMessages() => requestPreviousMessages();

  /// Loads older messages because the user asked for them, e.g. by moving
  /// past the oldest one loaded, even while automatic loading backs off.
  void requestPreviousMessages() {
    _isFillingPreviousMessagesBacklog = true;
    _loadPreviousMessages(userInitiated: true);
  }

  bool get _canLoadPreviousMessagesAutomatically =>
      _previousMessagesBackoff.allowsAutomaticLoad;

  void onScroll() {
    onFocusedTimelineScroll();

    final viewport = _readViewport();
    if (viewport == null || !_hasMorePreviousMessages) {
      return;
    }

    final position = viewport.metrics;
    if (position.maxScrollExtent <= 0) {
      return;
    }

    if (_isAtHistoryBoundary(viewport)) {
      _growPreviousMessagesTargetBacklog();
    }

    final estimatedMessagesBeforeViewport =
        _estimatedPreviousMessagesBeforeViewport(viewport);
    if (estimatedMessagesBeforeViewport == null ||
        estimatedMessagesBeforeViewport < _previousMessagesTargetBacklog) {
      _isFillingPreviousMessagesBacklog = true;
      _loadPreviousMessages(queueIfBusy: true);
    }
  }

  /// A focused timeline gets no new messages from sync: it loads newer pages
  /// ahead of the user and, once it has caught up and they scrolled down to
  /// the newest message, gives way to the live timeline, which looks the
  /// same there.
  void onFocusedTimelineScroll() {
    if (!_isFocused) {
      return;
    }
    final viewport = _readViewport();
    if (viewport == null) {
      return;
    }
    final position = viewport.metrics;
    final distanceToNewest = position.pixels - position.minScrollExtent;
    if (_hasMoreNewerMessages) {
      if (distanceToNewest <=
          position.viewportDimension * _newerMessagesPrefetchViewportFraction) {
        _loadNewerMessages();
      }
      return;
    }
    if (distanceToNewest <= 1 && viewport.isUserScrolling) {
      _onCaughtUpWithLive();
    }
  }

  void _loadNewerMessages() {
    if (_isLoadingNewerMessages ||
        !_hasMoreNewerMessages ||
        !_newerMessagesBackoff.allowsAutomaticLoad) {
      return;
    }
    _isLoadingNewerMessages = true;
    final timeline = _timeline;
    unawaited(
      timeline
          .loadNext(_newerMessagesPageSize)
          .then(
            (reachedEnd) {
              if (_isDisposed || !identical(timeline, _timeline)) {
                return;
              }
              _isLoadingNewerMessages = false;
              _hasMoreNewerMessages = !reachedEnd;
              _newerMessagesBackoff.reset();
              _afterLayout(() {
                if (!_isDisposed) {
                  onFocusedTimelineScroll();
                }
              });
            },
            onError: (Object error) {
              if (_isDisposed || !identical(timeline, _timeline)) {
                return;
              }
              _isLoadingNewerMessages = false;
              _newerMessagesBackoff.recordFailure();
              _onNewerPageFailed(error);
            },
          ),
    );
  }

  void _loadPreviousMessages({
    bool queueIfBusy = false,
    bool userInitiated = false,
  }) {
    if (!userInitiated && !_canLoadPreviousMessagesAutomatically) {
      return;
    }

    if (_isLoadingPreviousMessages) {
      if (queueIfBusy) {
        _queuedPreviousMessagesLoad = true;
      }
      return;
    }

    if (!_hasMorePreviousMessages) {
      return;
    }

    _isLoadingPreviousMessages = true;
    notifyListeners();
    final timeline = _timeline;
    unawaited(
      timeline
          .loadPrevious(_previousMessagesPageSize)
          .then(
            (reachedStart) => _onPreviousMessagesLoaded(
              timeline,
              success: true,
              reachedStart: reachedStart,
            ),
            onError: (Object error) => _onPreviousMessagesLoaded(
              timeline,
              success: false,
              reachedStart: false,
              error: error,
            ),
          ),
    );
  }

  int get _previousMessagesPageSize {
    if (_previousMessagesTargetBacklog >= 512) {
      return _expandedPreviousMessagesPageSize;
    }

    return _defaultPreviousMessagesPageSize;
  }

  void _ensurePreviousMessagesBacklog({required bool fillToHighWatermark}) {
    final viewport = _readViewport();
    if (viewport == null || !_hasMorePreviousMessages) {
      return;
    }

    final estimatedMessagesBeforeViewport =
        _estimatedPreviousMessagesBeforeViewport(viewport);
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

  double? _estimatedPreviousMessagesBeforeViewport(TimelineViewport viewport) {
    if (viewport.messageCount == 0) {
      return null;
    }

    final position = viewport.metrics;
    final scrollableExtent =
        position.maxScrollExtent - position.minScrollExtent;
    if (scrollableExtent <= 0) {
      return 0;
    }

    final averageMessageExtent = scrollableExtent / viewport.messageCount;
    if (averageMessageExtent <= 0) {
      return null;
    }

    final distanceToHistoryBoundary =
        position.maxScrollExtent - position.pixels;
    return distanceToHistoryBoundary.clamp(0, double.infinity) /
        averageMessageExtent;
  }

  bool _isAtHistoryBoundary(TimelineViewport viewport) {
    final position = viewport.metrics;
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
    final viewport = _readViewport();
    if (viewport == null ||
        _isLoadingPreviousMessages ||
        !_hasMorePreviousMessages ||
        !_canLoadPreviousMessagesAutomatically ||
        _viewportFillPreviousMessagesPageCount >=
            _viewportFillPreviousMessagesPageLimit) {
      return;
    }

    if (viewport.metrics.maxScrollExtent > 0) {
      return;
    }

    _viewportFillPreviousMessagesPageCount++;
    _loadPreviousMessages(queueIfBusy: true);
  }

  @override
  void dispose() {
    _isDisposed = true;
    _previousMessagesRetryTimer?.cancel();
    super.dispose();
  }
}
