import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!runs:localhost';

ChatMessage _text(int index, {String? replyTo}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@bob:localhost',
  senderName: 'Bob',
  body: 'message #$index.',
  replyToEventId: replyTo,
  timestamp: DateTime(2026, 11, 3, 12, index ~/ 60, index % 60),
);

ChatMessage _deleted(int index) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@bob:localhost',
  senderName: 'Bob',
  body: '',
  content: const RedactedContent(
    ChatRedaction(redactedById: '@carol:localhost', redactedByName: 'Carol'),
  ),
  timestamp: DateTime(2026, 11, 3, 12, index ~/ 60, index % 60),
);

/// [count] messages of which those at [deleted] are deleted.
List<ChatMessage> _timelineOf(int count, Set<int> deleted) => [
  for (var index = 0; index < count; index++)
    deleted.contains(index) ? _deleted(index) : _text(index),
];

void main() {
  late FakeNative native;
  const note = "Carol deleted Bob's message";

  setUp(() {
    native = FakeNative(responses: chatRoomResponses);
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    clearChatRoomCaches();
  });

  Future<AppSettingsController> pumpRoom(
    WidgetTester tester,
    FakeTimeline timeline, {
    bool showDeletedMessages = true,
    bool animateDeletion = false,
    bool reduceMotion = false,
  }) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Created outside the fake async zone, whose microtasks would hold up
    // the writes.
    final settings = (await tester.runAsync(() async {
      final settings = createTestSettings();
      await settings.setShowDeletedMessages(showDeletedMessages);
      await settings.setAnimateMessageDeletion(animateDeletion);
      return settings;
    }))!;
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: reduceMotion),
            child: child!,
          ),
          home: ChatRoomPage(
            key: UniqueKey(),
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return settings;
  }

  Finder runLine(int count) => find.text('Carol deleted $count messages');
  Finder notes() => find.textContaining(note);
  Finder messageText(int index) =>
      find.textContaining('message #$index.', findRichText: true);

  ScrollPosition scrollPosition(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable).first).position;

  List<Map<String, Object?>> readPositions() =>
      native.argsOf('mark_room_read_up_to');

  testWidgets('deleted messages in a row fold into one line, and one on its '
      'own stays as it was', (tester) async {
    await pumpRoom(
      tester,
      FakeTimeline(messages: _timelineOf(8, {1, 2, 3, 5})),
    );

    expect(runLine(3), findsOneWidget);
    expect(notes(), findsOneWidget, reason: 'only the single one keeps a note');
    expect(
      tester.getTopLeft(notes()).dy,
      greaterThan(tester.getTopLeft(messageText(4)).dy),
    );
    expect(
      tester.getTopLeft(runLine(3)).dy,
      lessThan(tester.getTopLeft(messageText(4)).dy),
    );
  });

  testWidgets('a message that is shown between them makes two lines', (
    tester,
  ) async {
    await pumpRoom(
      tester,
      FakeTimeline(messages: _timelineOf(8, {1, 2, 4, 5, 6})),
    );

    expect(runLine(2), findsOneWidget);
    expect(runLine(3), findsOneWidget);
    expect(notes(), findsNothing);
    final between = tester.getTopLeft(messageText(3)).dy;
    expect(tester.getTopLeft(runLine(2)).dy, lessThan(between));
    expect(tester.getTopLeft(runLine(3)).dy, greaterThan(between));
  });

  testWidgets('the line unfolds the notes below it and folds them again', (
    tester,
  ) async {
    await pumpRoom(
      tester,
      FakeTimeline(messages: _timelineOf(8, {1, 2, 3, 5})),
    );

    await tester.tap(runLine(3));
    await tester.pumpAndSettle();

    expect(runLine(3), findsOneWidget);
    expect(notes(), findsNWidgets(4));
    final lineTop = tester.getTopLeft(runLine(3)).dy;
    for (final element in notes().evaluate()) {
      expect(
        tester.getTopLeft(find.byElementPredicate((e) => e == element)).dy,
        greaterThan(lineTop),
      );
    }

    await tester.tap(runLine(3));
    await tester.pumpAndSettle();

    expect(runLine(3), findsOneWidget);
    expect(notes(), findsOneWidget);
  });

  testWidgets('with deleted messages hidden there is no line at all', (
    tester,
  ) async {
    final settings = await pumpRoom(
      tester,
      FakeTimeline(messages: _timelineOf(8, {1, 2, 3, 5})),
      showDeletedMessages: false,
    );

    expect(find.textContaining('deleted'), findsNothing);
    expect(messageText(0), findsOneWidget);
    expect(messageText(4), findsOneWidget);

    unawaited(settings.setShowDeletedMessages(true));
    await tester.pumpAndSettle();
    expect(runLine(3), findsOneWidget);

    unawaited(settings.setShowDeletedMessages(false));
    await tester.pumpAndSettle();
    expect(find.textContaining('deleted'), findsNothing);
  });

  for (final (target, which) in [(12, 'one it hides'), (10, 'the oldest')]) {
    testWidgets('jumping to a folded message unfolds its run: $which', (
      tester,
    ) async {
      final messages = _timelineOf(60, {10, 11, 12, 13});
      messages[59] = _text(59, replyTo: '\$event$target');
      await pumpRoom(tester, FakeTimeline(messages: messages));
      expect(runLine(4), findsNothing, reason: 'far above the viewport');

      await tester.tap(
        find.descendant(
          of: find.ancestor(
            of: messageText(59),
            matching: find.byWidgetPredicate(
              (widget) => widget.runtimeType.toString() == 'MessageBubble',
            ),
          ),
          matching: find.byWidgetPredicate(
            (widget) => widget.runtimeType.toString() == '_BubbleReplyPreview',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(runLine(4), findsOneWidget);
      expect(notes(), findsNWidgets(4));
      final list = tester.getRect(find.byType(Scrollable).first);
      final line = tester.getRect(runLine(4));
      expect(line.top, greaterThanOrEqualTo(list.top));
      expect(line.bottom, lessThanOrEqualTo(list.bottom));
    });
  }

  testWidgets('the line stays where it is while its run unfolds and folds, '
      'scrolled up or at the newest message', (tester) async {
    final messages = _timelineOf(60, {50, 51, 52, 53, 54});
    await pumpRoom(tester, FakeTimeline(messages: messages));

    // Rows the list first laid out by estimate settle on what they measure,
    // within a pixel; a note is far taller than that.
    for (final scrolledUpBy in [0.0, 80.0]) {
      scrollPosition(tester).jumpTo(scrolledUpBy);
      await tester.pumpAndSettle();
      final pixelsBefore = scrollPosition(tester).pixels;
      final lineBefore = tester.getTopLeft(runLine(5)).dy;
      final aboveBefore = tester.getTopLeft(messageText(49)).dy;
      final belowBefore = tester.getTopLeft(messageText(55)).dy;

      await tester.tap(runLine(5));
      await tester.pump();

      expect(notes(), findsNWidgets(5));
      expect(
        tester.getTopLeft(runLine(5)).dy,
        moreOrLessEquals(lineBefore, epsilon: 1.5),
      );
      expect(
        tester.getTopLeft(messageText(49)).dy,
        moreOrLessEquals(aboveBefore, epsilon: 1.5),
      );
      expect(tester.getTopLeft(messageText(55)).dy, greaterThan(belowBefore));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(runLine(5)).dy,
        moreOrLessEquals(lineBefore, epsilon: 1.5),
      );

      await tester.tap(runLine(5));
      await tester.pump();

      expect(notes(), findsNothing);
      expect(
        tester.getTopLeft(runLine(5)).dy,
        moreOrLessEquals(lineBefore, epsilon: 1.5),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(runLine(5)).dy,
        moreOrLessEquals(lineBefore, epsilon: 1.5),
      );
      expect(
        tester.getTopLeft(messageText(55)).dy,
        moreOrLessEquals(belowBefore, epsilon: 1.5),
      );
      expect(
        scrollPosition(tester).pixels,
        moreOrLessEquals(pixelsBefore, epsilon: 1.5),
      );
    }
  });

  testWidgets('the notes a run unfolds fade in below the line', (tester) async {
    await pumpRoom(tester, FakeTimeline(messages: _timelineOf(8, {1, 2, 3})));
    double faintestOpacityOver(Finder row) => tester
        .widgetList<FadeTransition>(
          find.ancestor(of: row, matching: find.byType(FadeTransition)),
        )
        .map((fade) => fade.opacity.value)
        .reduce(math.min);

    await tester.tap(runLine(3));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(faintestOpacityOver(notes().first), lessThan(1));
    expect(faintestOpacityOver(runLine(3)), 1);
    expect(faintestOpacityOver(messageText(4)), 1);

    await tester.pumpAndSettle();
    expect(faintestOpacityOver(notes().first), 1);
  });

  testWidgets('with reduced motion the notes are there at once', (
    tester,
  ) async {
    await pumpRoom(
      tester,
      FakeTimeline(messages: _timelineOf(8, {1, 2, 3})),
      reduceMotion: true,
    );
    final belowBefore = tester.getTopLeft(messageText(4)).dy;

    await tester.tap(runLine(3));
    await tester.pump();

    expect(notes(), findsNWidgets(3));
    expect(
      tester
          .widgetList<FadeTransition>(
            find.ancestor(
              of: notes().first,
              matching: find.byType(FadeTransition),
            ),
          )
          .every((fade) => fade.opacity.value == 1),
      isTrue,
    );
    expect(tester.getTopLeft(messageText(4)).dy, greaterThan(belowBefore));
  });

  testWidgets('reading the line reads all it stands for', (tester) async {
    final timeline = FakeTimeline(
      messages: _timelineOf(60, {57, 58, 59}),
      readMarkerMessageId: 'id55',
    );
    await pumpRoom(tester, timeline);

    expect(runLine(3), findsOneWidget);
    expect(readPositions().last, {
      'roomId': _roomId,
      'eventId': r'$event59',
      'reachedLatest': true,
      'showsDeletedMessages': true,
    });
    final reportsBefore = readPositions().length;

    await tester.tap(runLine(3));
    await tester.pumpAndSettle();
    await tester.tap(runLine(3));
    await tester.pumpAndSettle();

    expect(
      readPositions().length,
      reportsBefore,
      reason: 'unfolding what was read reads nothing new',
    );
  });

  testWidgets('a run read up to its line reads a message that joins it', (
    tester,
  ) async {
    // Taller than the list, so neither is read while the line is.
    List<ChatMessage> timelineWith(Set<int> deleted) => [
      for (final message in _timelineOf(40, deleted))
        !message.isDeleted && (message.id == 'id32' || message.id == 'id33')
            ? ChatMessage(
                id: message.id,
                eventId: message.eventId,
                senderId: message.senderId,
                senderName: message.senderName,
                body: '${message.body} ${'word ' * 900}',
                timestamp: message.timestamp,
              )
            : message,
    ];
    final timeline = FakeTimeline(
      messages: timelineWith({30, 31}),
      readMarkerMessageId: 'id29',
    );
    await pumpRoom(tester, timeline);
    expect(runLine(2), findsOneWidget);
    expect(readPositions().last['eventId'], r'$event31');
    expect(readPositions().last['reachedLatest'], isFalse);

    timeline.replaceMessages(timelineWith({30, 31, 32}));
    await tester.pumpAndSettle();
    expect(runLine(3), findsOneWidget);
    scrollPosition(tester).jumpTo(scrollPosition(tester).pixels + 1);
    await tester.pumpAndSettle();

    expect(readPositions().last['eventId'], r'$event32');
    expect(readPositions().last['reachedLatest'], isFalse);
  });

  testWidgets('a message deleted next to a folded run joins its count', (
    tester,
  ) async {
    final timeline = FakeTimeline(messages: _timelineOf(8, {1, 2}));
    await pumpRoom(tester, timeline);
    expect(runLine(2), findsOneWidget);

    timeline.replaceMessages(_timelineOf(8, {1, 2, 3}));
    await tester.pumpAndSettle();

    expect(runLine(3), findsOneWidget);
    expect(runLine(2), findsNothing);
    expect(notes(), findsNothing);
    expect(messageText(3), findsNothing);
  });

  testWidgets('a message crumbling away next to a folded run joins it once '
      'it has gone, leaving no note of its own', (tester) async {
    final timeline = FakeTimeline(messages: _timelineOf(8, {1, 2}));
    await pumpRoom(tester, timeline, animateDeletion: true);

    timeline.replaceMessages(_timelineOf(8, {1, 2, 3}));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(runLine(2), findsOneWidget, reason: 'not counted while it crumbles');
    expect(runLine(3), findsNothing);
    expect(notes(), findsNothing);

    await tester.pumpAndSettle();
    expect(runLine(3), findsOneWidget);
    expect(runLine(2), findsNothing);
    expect(notes(), findsNothing);
  });

  testWidgets('a message crumbling away between two folded runs joins them '
      'once it has gone', (tester) async {
    final timeline = FakeTimeline(messages: _timelineOf(9, {1, 2, 4, 5}));
    await pumpRoom(tester, timeline, animateDeletion: true);
    expect(runLine(2), findsNWidgets(2));

    timeline.replaceMessages(_timelineOf(9, {1, 2, 3, 4, 5}));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(runLine(2), findsNWidgets(2), reason: 'both stay while it crumbles');
    expect(runLine(5), findsNothing);

    await tester.pumpAndSettle();
    expect(runLine(5), findsOneWidget);
    expect(runLine(2), findsNothing);
    expect(notes(), findsNothing);
  });

  testWidgets('with reduced motion a deleted message joins the run at once', (
    tester,
  ) async {
    final timeline = FakeTimeline(messages: _timelineOf(9, {1, 2, 4, 5}));
    await pumpRoom(tester, timeline, animateDeletion: true, reduceMotion: true);

    timeline.replaceMessages(_timelineOf(9, {1, 2, 3, 4, 5}));
    await tester.pump();
    await tester.pump();

    expect(runLine(5), findsOneWidget);
    expect(runLine(2), findsNothing);
  });

  testWidgets('two messages crumbling away together end up as one line, '
      'out of the note the older one leaves', (tester) async {
    final timeline = FakeTimeline(messages: _timelineOf(8, {}));
    await pumpRoom(tester, timeline, animateDeletion: true);

    timeline.replaceMessages(_timelineOf(8, {3, 4}));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(runLine(2), findsNothing);
    final crumbling = find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == '_DissolvingRow',
    );
    expect(crumbling, findsNWidgets(2));
    final note = find.descendant(of: crumbling, matching: notes());
    expect(note, findsOneWidget);
    final olderRow = [
      tester.getRect(crumbling.at(0)),
      tester.getRect(crumbling.at(1)),
    ].reduce((a, b) => a.top < b.top ? a : b);
    expect(olderRow.contains(tester.getCenter(note)), isTrue);

    await tester.pumpAndSettle();
    expect(runLine(2), findsOneWidget);
    expect(notes(), findsNothing);
  });

  testWidgets('a message deleted in an unfolded run shows its note', (
    tester,
  ) async {
    final timeline = FakeTimeline(messages: _timelineOf(8, {1, 2}));
    await pumpRoom(tester, timeline);
    await tester.tap(runLine(2));
    await tester.pumpAndSettle();

    timeline.replaceMessages(_timelineOf(8, {1, 2, 3}));
    await tester.pumpAndSettle();

    expect(runLine(3), findsOneWidget);
    expect(notes(), findsNWidgets(3));
  });
}
