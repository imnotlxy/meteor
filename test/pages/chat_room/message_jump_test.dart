import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

const _roomId = '!room:localhost';

/// Answers every hub command with an empty success, so the page can run
/// without the Rust library.
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final List<String> commands = [];

  /// Event ids `message_search` finds, newest first.
  List<String> searchResults = const [];
  final StreamController<NativeEvent> _events = StreamController.broadcast();

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    commands.add(name);
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'pinned_messages' => jsonEncode({
          'roomId': _roomId,
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
        'message_search' => jsonEncode({
          'messages': [
            for (final eventId in searchResults) _searchHit(eventId),
          ],
          'reachedStart': true,
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

Map<String, Object?> _searchHit(String eventId) => {
  'id': 'hit-$eventId',
  'eventId': eventId,
  'isSystem': false,
  'senderId': '@l65_bob:localhost',
  'senderName': 'bob',
  'body': 'needle $eventId',
  'timestampMillis': 0,
  'isSticker': false,
  'isMe': false,
  'canDelete': false,
  'canEdit': false,
  'canForward': false,
  'isPinned': false,
  'canPin': false,
  'isEdited': false,
  'isVoiceMessage': false,
  'isUnableToDecrypt': false,
  'isSpoiler': false,
  'reactions': <Object>[],
  'readReceiptUserIds': <Object>[],
  'audioWaveform': <Object>[],
};

class _FakeTimeline implements ChatTimelineSource {
  _FakeTimeline(
    this.messages, {
    this.focusedEventId,
    this.newerPages = const [],
    this.newerPagesGate,
  });

  List<ChatMessage> messages;

  /// Pages [loadNext] appends, oldest first.
  final List<List<ChatMessage>> newerPages;

  /// Holds [loadNext] back until completed.
  final Future<void>? newerPagesGate;
  int loadNextCalls = 0;
  bool isDisposed = false;
  final StreamController<int> _changes = StreamController.broadcast();

  @override
  final String? focusedEventId;

  @override
  Stream<int> get changes => _changes.stream;

  @override
  Stream<TimelineLifecycle> get lifecycle => const Stream.empty();

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => true;

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async => true;

  @override
  Future<bool> loadNext(int limit) async {
    await newerPagesGate;
    if (loadNextCalls < newerPages.length) {
      final last = messages.last;
      messages = [
        ...messages.take(messages.length - 1),
        ChatMessage(
          id: last.id,
          eventId: last.eventId,
          senderId: last.senderId,
          senderName: last.senderName,
          body: last.body,
          timestamp: last.timestamp,
        ),
        ...newerPages[loadNextCalls],
      ];
      _changes.add(++loadNextCalls);
    }
    return loadNextCalls == newerPages.length;
  }

  @override
  List<ChatMessage>? readMessages() => messages;

  @override
  void dispose() => isDisposed = true;
}

ChatMessage _message(int index, {String? body, String? replyTo}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@l65_bob:localhost',
  senderName: 'bob',
  body: body ?? 'message $index',
  timestamp: DateTime(2026, 10, 29, 12, index ~/ 60, index % 60),
  replyToEventId: replyTo,
);

/// History far older than the live timeline; `$ancient` is number 20.
ChatMessage _ancient(int index) => ChatMessage(
  id: 'ancient$index',
  eventId: index == 20 ? r'$ancient' : '\$ancient$index',
  senderId: '@l65_bob:localhost',
  senderName: 'bob',
  body: 'ancient #$index.',
  timestamp: DateTime(2025, 1, 1, index ~/ 60, index % 60),
);

void main() {
  late _FakeNative native;
  late _FakeTimeline live;
  late List<_FakeTimeline> focused;
  Completer<void>? newerPagesGate;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    live = _FakeTimeline([
      for (var i = 0; i < 60; i++) _message(i),
      _message(60, body: 'reply to old', replyTo: r'$event2'),
      _message(61, body: 'reply to unloaded', replyTo: r'$ancient'),
      _message(62, body: 'reply to recent', replyTo: r'$event59'),
    ]);
    focused = [];
    newerPagesGate = null;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  ChatTimelineSource timelineFactory(
    String roomId, {
    String? threadRootEventId,
    String? focusedEventId,
  }) {
    if (focusedEventId == null) {
      return live;
    }
    expect(focusedEventId, anyOf(r'$ancient', r'$deleted'));
    final timeline = _FakeTimeline(
      [for (var i = 0; i <= 40; i++) _ancient(i)],
      focusedEventId: focusedEventId,
      newerPages: [
        for (var page = 0; page < 3; page++)
          [
            for (var i = 41 + page * 150; i < 191 + page * 150; i++)
              _ancient(i),
          ],
      ],
      newerPagesGate: newerPagesGate?.future,
    );
    focused.add(timeline);
    return timeline;
  }

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: timelineFactory,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder bubbleWithText(String text) => find.ancestor(
    of: find.textContaining(text, findRichText: true),
    matching: find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == '_MessageBubble',
    ),
  );

  Finder replyQuoteOf(String replyBody) => find.descendant(
    of: bubbleWithText(replyBody),
    matching: find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == '_BubbleReplyPreview',
    ),
  );

  Future<void> pumpFrames(WidgetTester tester, Duration duration) async {
    const frame = Duration(milliseconds: 16);
    for (var elapsed = Duration.zero; elapsed < duration; elapsed += frame) {
      await tester.pump(frame);
    }
  }

  double highlightAlphaOf(WidgetTester tester, String messageId) {
    final box = tester.widget<DecoratedBox>(
      find.byKey(ValueKey('jump-highlight-$messageId')),
    );
    return (box.decoration as BoxDecoration).color!.a;
  }

  double scrollOffset(WidgetTester tester) => tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position
      .pixels;

  testWidgets('a target already on screen is highlighted without scrolling', (
    tester,
  ) async {
    await pumpPage(tester);
    expect(find.textContaining('message 59', findRichText: true), findsWidgets);
    final offsetBefore = scrollOffset(tester);

    await tester.tap(replyQuoteOf('reply to recent'));
    await pumpFrames(tester, const Duration(milliseconds: 400));

    expect(scrollOffset(tester), offsetBefore);
    expect(highlightAlphaOf(tester, 'id59'), greaterThan(0.5));

    await tester.pumpAndSettle();
    expect(highlightAlphaOf(tester, 'id59'), 0);
    expect(focused, isEmpty);
  });

  testWidgets('a loaded target off screen is scrolled to and highlighted', (
    tester,
  ) async {
    await pumpPage(tester);
    expect(find.byKey(const ValueKey('jump-highlight-id2')), findsNothing);
    final offsetBefore = scrollOffset(tester);

    await tester.tap(replyQuoteOf('reply to old'));
    await pumpFrames(tester, const Duration(milliseconds: 700));

    expect(scrollOffset(tester), greaterThan(offsetBefore));
    final listRect = tester.getRect(find.byType(Scrollable).first);
    final targetRect = tester.getRect(
      find.byKey(const ValueKey('jump-highlight-id2')),
    );
    expect(targetRect.top, greaterThanOrEqualTo(listRect.top));
    expect(targetRect.bottom, lessThanOrEqualTo(listRect.bottom));
    expect(highlightAlphaOf(tester, 'id2'), greaterThan(0.5));
    expect(focused, isEmpty);
  });

  testWidgets('loading newer messages keeps an unloaded target in place', (
    tester,
  ) async {
    newerPagesGate = Completer<void>();
    await pumpPage(tester);

    await tester.tap(replyQuoteOf('reply to unloaded'));
    await pumpFrames(tester, const Duration(milliseconds: 300));
    final target = find.byKey(const ValueKey('jump-highlight-ancient20'));
    final listRect = tester.getRect(find.byType(Scrollable).first);
    final targetTop = tester.getRect(target).top;
    expect(targetTop, greaterThan(listRect.top));
    expect(tester.getRect(target).bottom, lessThan(listRect.bottom));
    expect(focused.single.loadNextCalls, 0);

    // A page far taller than the viewport and its materialized margin.
    newerPagesGate!.complete();
    await pumpFrames(tester, const Duration(seconds: 2));

    expect(focused.single.loadNextCalls, 1);
    expect(tester.getRect(target).top, moreOrLessEquals(targetTop, epsilon: 1));
  });

  testWidgets('an unloaded target opens a focused timeline that returns to '
      'live', (tester) async {
    await pumpPage(tester);

    await tester.tap(replyQuoteOf('reply to unloaded'));
    await tester.pumpAndSettle();

    expect(focused.single.focusedEventId, r'$ancient');
    expect(
      find.textContaining('ancient #20.', findRichText: true),
      findsWidgets,
    );
    expect(find.textContaining('message 59', findRichText: true), findsNothing);
    expect(highlightAlphaOf(tester, 'ancient20'), 0);

    final l10n = lookupAppLocalizations(const Locale('en'));
    await tester.tap(find.byTooltip(l10n.chatRoomJumpToLatest));
    await tester.pumpAndSettle();

    expect(focused.single.isDisposed, isTrue);
    expect(live.isDisposed, isFalse);
    expect(
      find.textContaining('ancient #20.', findRichText: true),
      findsNothing,
    );
    expect(
      find.textContaining('reply to recent', findRichText: true),
      findsWidgets,
    );
    expect(find.byTooltip(l10n.chatRoomJumpToLatest), findsNothing);
  });

  Future<void> searchAndOpen(WidgetTester tester, String eventId) async {
    native.searchResults = [eventId];
    final l10n = lookupAppLocalizations(const Locale('en'));
    await tester.tap(find.byTooltip(l10n.messageSearchTitle));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, 'needle');
    await tester.pumpAndSettle(const Duration(milliseconds: 300));
    await tester.tap(find.text('needle $eventId', findRichText: true));
    await tester.pumpAndSettle();
  }

  testWidgets('an unloaded search result is loaded before the search closes', (
    tester,
  ) async {
    await pumpPage(tester);

    await searchAndOpen(tester, r'$ancient');

    expect(find.byType(TextField), findsOneWidget, reason: 'search closed');
    expect(focused.single.focusedEventId, r'$ancient');
    expect(focused.single.isDisposed, isFalse);
    expect(
      find.textContaining('ancient #20.', findRichText: true),
      findsWidgets,
    );
  });

  testWidgets('a search result that is gone is reported on the search page', (
    tester,
  ) async {
    await pumpPage(tester);

    await searchAndOpen(tester, r'$deleted');

    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.messageSearchResultUnavailable), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(focused.single.isDisposed, isTrue);
  });
}
