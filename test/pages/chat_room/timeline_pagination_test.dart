import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/timeline_pagination.dart';

import '../../support/fake_timeline.dart';

/// A timeline whose pages the test completes one by one.
class _PagedTimeline extends FakeTimeline {
  _PagedTimeline({super.focusedEventId});

  final List<Completer<bool>> previousPages = [];
  final List<Completer<bool>> newerPages = [];

  @override
  Future<bool> loadPrevious(int limit) {
    loadPreviousCalls++;
    final page = Completer<bool>();
    previousPages.add(page);
    return page.future;
  }

  @override
  Future<bool> loadNext(int limit) {
    final page = Completer<bool>();
    newerPages.add(page);
    return page.future;
  }
}

/// A list of [messageCount] messages that are 100 pixels tall each, in a
/// 600 pixel viewport scrolled [pixels] away from the newest message.
TimelineViewport _viewport({
  required int messageCount,
  double pixels = 0,
  bool isUserScrolling = false,
}) => TimelineViewport(
  metrics: FixedScrollMetrics(
    minScrollExtent: 0,
    maxScrollExtent: messageCount * 100.0,
    pixels: pixels,
    viewportDimension: 600,
    axisDirection: AxisDirection.up,
    devicePixelRatio: 1,
  ),
  messageCount: messageCount,
  isUserScrolling: isUserScrolling,
);

void main() {
  late TimelineViewport? viewport;
  late List<Object> previousFailures;
  late List<Object> newerFailures;
  late int caughtUpWithLive;
  late List<VoidCallback> pendingLayout;
  late TimelinePaginationController pagination;

  setUp(() {
    viewport = null;
    previousFailures = [];
    newerFailures = [];
    caughtUpWithLive = 0;
    pendingLayout = [];
    pagination = TimelinePaginationController(
      readViewport: () => viewport,
      onPreviousPageFailed: previousFailures.add,
      onNewerPageFailed: newerFailures.add,
      onCaughtUpWithLive: () => caughtUpWithLive++,
      afterLayout: pendingLayout.add,
    );
  });

  tearDown(() => pagination.dispose());

  /// Settles a page's result and lays the list out after it.
  Future<void> settle() async {
    await Future<void>.delayed(Duration.zero);
    final callbacks = [...pendingLayout];
    pendingLayout.clear();
    for (final callback in callbacks) {
      callback();
    }
  }

  test('loads nothing before the list is laid out', () {
    final timeline = _PagedTimeline();
    pagination.reset(timeline, isFocused: false);

    pagination
      ..loadPreviousMessagesIfNeeded()
      ..onScroll();

    expect(timeline.loadPreviousCalls, 0);
  });

  test(
    'fills the backlog ahead of the user up to its high watermark',
    () async {
      final timeline = _PagedTimeline();
      pagination.reset(timeline, isFocused: false);
      viewport = _viewport(messageCount: 100);

      pagination.loadPreviousMessagesIfNeeded();
      expect(timeline.loadPreviousCalls, 1);
      expect(pagination.isLoadingPreviousMessages, isTrue);

      viewport = _viewport(messageCount: 150);
      timeline.previousPages.last.complete(false);
      await settle();
      expect(timeline.loadPreviousCalls, 2);

      viewport = _viewport(messageCount: 200);
      timeline.previousPages.last.complete(false);
      await settle();
      expect(timeline.loadPreviousCalls, 2);
      expect(pagination.isLoadingPreviousMessages, isFalse);
    },
  );

  test('queues a load asked for while a page is loading', () async {
    final timeline = _PagedTimeline();
    pagination.reset(timeline, isFocused: false);
    viewport = _viewport(messageCount: 50);

    pagination
      ..onScroll()
      ..onScroll();
    expect(timeline.loadPreviousCalls, 1);

    timeline.previousPages.last.complete(false);
    await settle();
    expect(timeline.loadPreviousCalls, 2);
  });

  test('stops once the start of the room is reached', () async {
    final timeline = _PagedTimeline();
    pagination.reset(timeline, isFocused: false);
    viewport = _viewport(messageCount: 50);

    pagination.onScroll();
    timeline.previousPages.last.complete(true);
    await settle();
    pagination.onScroll();

    expect(timeline.loadPreviousCalls, 1);
    expect(pagination.hasMorePreviousMessages, isFalse);
  });

  test('holds back after a failure until the user retries', () async {
    final timeline = _PagedTimeline();
    pagination.reset(timeline, isFocused: false);
    viewport = _viewport(messageCount: 50);
    var notifications = 0;
    pagination.addListener(() => notifications++);

    pagination.onScroll();
    timeline.previousPages.last.completeError(StateError('offline'));
    await settle();

    expect(previousFailures, [isA<StateError>()]);
    expect(pagination.hasPreviousMessagesLoadFailed, isTrue);
    expect(notifications, 2);

    pagination
      ..onScroll()
      ..loadPreviousMessagesIfNeeded();
    expect(timeline.loadPreviousCalls, 1);

    pagination.retryPreviousMessages();
    expect(timeline.loadPreviousCalls, 2);
    timeline.previousPages.last.complete(false);
    await settle();
    expect(pagination.hasPreviousMessagesLoadFailed, isFalse);
  });

  test('resumes after a failure once sync recovers', () async {
    final timeline = _PagedTimeline();
    pagination.reset(timeline, isFocused: false);
    viewport = _viewport(messageCount: 50);

    pagination.onScroll();
    timeline.previousPages.last.completeError(StateError('offline'));
    await settle();
    pagination.onSyncRecovered();

    expect(timeline.loadPreviousCalls, 2);
  });

  test('drops the results of a timeline that is no longer shown', () async {
    final replaced = _PagedTimeline();
    pagination.reset(replaced, isFocused: false);
    viewport = _viewport(messageCount: 50);
    pagination.onScroll();

    final shown = _PagedTimeline();
    pagination.reset(shown, isFocused: false);
    pagination.onScroll();
    replaced.previousPages.last.completeError(StateError('gone'));
    await settle();

    expect(previousFailures, isEmpty);
    expect(pagination.isLoadingPreviousMessages, isTrue);
    expect(shown.loadPreviousCalls, 1);
  });

  test('drops results arriving after it was disposed', () async {
    final timeline = _PagedTimeline();
    final disposed = TimelinePaginationController(
      readViewport: () => _viewport(messageCount: 50),
      onPreviousPageFailed: previousFailures.add,
      onNewerPageFailed: newerFailures.add,
      onCaughtUpWithLive: () => caughtUpWithLive++,
      afterLayout: pendingLayout.add,
    )..reset(timeline, isFocused: false);
    disposed.onScroll();

    disposed.dispose();
    timeline.previousPages.last.completeError(StateError('gone'));
    await settle();

    expect(previousFailures, isEmpty);
  });

  test('shows a history gap like a failed page until it is filled', () async {
    final timeline = _PagedTimeline();
    pagination.reset(timeline, isFocused: false);
    viewport = _viewport(messageCount: 50);
    pagination.onScroll();
    timeline.previousPages.last.complete(true);
    await settle();

    pagination.onHistoryGap(filled: false, reachedStart: false);
    expect(pagination.hasMorePreviousMessages, isTrue);
    expect(pagination.hasPreviousMessagesLoadFailed, isTrue);
    expect(timeline.loadPreviousCalls, 1);

    pagination.onHistoryGap(filled: true, reachedStart: false);
    expect(pagination.hasPreviousMessagesLoadFailed, isFalse);
    await settle();
    expect(timeline.loadPreviousCalls, 2);
  });

  test('a filled gap at the start of the room loads nothing more', () async {
    final timeline = _PagedTimeline();
    pagination.reset(timeline, isFocused: false);
    viewport = _viewport(messageCount: 50);

    pagination.onHistoryGap(filled: true, reachedStart: true);
    await settle();

    expect(pagination.hasMorePreviousMessages, isFalse);
    expect(timeline.loadPreviousCalls, 0);
  });

  group('a focused timeline', () {
    test('loads newer pages near the newest message', () async {
      final timeline = _PagedTimeline(focusedEventId: r'$focused');
      pagination.reset(timeline, isFocused: true);
      viewport = _viewport(messageCount: 300, pixels: 2000);

      pagination.onFocusedTimelineScroll();
      expect(timeline.newerPages, isEmpty);

      viewport = _viewport(messageCount: 300, pixels: 500);
      pagination
        ..onFocusedTimelineScroll()
        ..onFocusedTimelineScroll();
      expect(timeline.newerPages, hasLength(1));

      timeline.newerPages.last.complete(false);
      await settle();
      expect(timeline.newerPages, hasLength(2));
    });

    test('gives way to the live timeline once the user scrolled to the '
        'newest message', () async {
      final timeline = _PagedTimeline(focusedEventId: r'$focused');
      pagination.reset(timeline, isFocused: true);
      viewport = _viewport(messageCount: 300);

      pagination.onFocusedTimelineScroll();
      timeline.newerPages.last.complete(true);
      await settle();
      expect(caughtUpWithLive, 0);

      viewport = _viewport(messageCount: 300, isUserScrolling: true);
      pagination.onFocusedTimelineScroll();
      expect(caughtUpWithLive, 1);
    });

    test('reports a failed newer page and holds back', () async {
      final timeline = _PagedTimeline(focusedEventId: r'$focused');
      pagination.reset(timeline, isFocused: true);
      viewport = _viewport(messageCount: 300);

      pagination.onFocusedTimelineScroll();
      timeline.newerPages.last.completeError(StateError('offline'));
      await settle();
      pagination.onFocusedTimelineScroll();

      expect(newerFailures, [isA<StateError>()]);
      expect(timeline.newerPages, hasLength(1));
    });
  });

  test('a live timeline never loads newer pages', () {
    final timeline = _PagedTimeline();
    pagination.reset(timeline, isFocused: false);
    viewport = _viewport(messageCount: 300, isUserScrolling: true);

    pagination.onScroll();

    expect(timeline.newerPages, isEmpty);
    expect(caughtUpWithLive, 0);
  });
}
