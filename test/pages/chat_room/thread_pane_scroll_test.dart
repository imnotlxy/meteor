import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!room:localhost';

/// Long enough to wrap onto several lines, more of them once the thread pane
/// narrows the timeline.
String _body(int index) =>
    'message $index ${List.filled(12 + index % 7, 'lorem ipsum dolor').join(' ')}';

ChatMessage _message(int index, {required int rootIndex}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@l65_bob:localhost',
  senderName: 'bob',
  body: _body(index),
  timestamp: DateTime(2026, 10, 29, 12, index ~/ 60, index % 60),
  threadSummary: index == rootIndex
      ? const ChatThreadSummary(replyCount: 2)
      : null,
);

void main() {
  // Far enough into the history that the rows the pane rewraps change the
  // estimated scroll offset of the screen by more than the rows built
  // around it.
  var rootIndex = 30;
  var replies = 0;

  setUp(() {
    rootIndex = 30;
    replies = 0;
    MeteorNative.instanceForTesting = FakeNative(
      responses: {...chatRoomResponses, 'send_message': null},
    );
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    clearChatRoomCaches();
  });

  ChatTimelineSource timelineFactory(
    String roomId, {
    String? threadRootEventId,
    String? focusedEventId,
  }) {
    if (threadRootEventId != null) {
      return FakeTimeline(
        messages: [
          _message(rootIndex, rootIndex: rootIndex),
          for (var i = 0; i < replies; i++)
            _message(100 + i, rootIndex: rootIndex),
        ],
      );
    }
    return FakeTimeline(
      messages: [
        for (var i = 0; i < 80; i++) _message(i, rootIndex: rootIndex),
      ],
    );
  }

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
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

  final threadSummary = find.textContaining('2 replies', findRichText: true);

  Finder bubbleOf(int index) => find
      .ancestor(
        of: find.textContaining('message $index ', findRichText: true),
        matching: find.byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == 'MessageBubble',
        ),
      )
      .first;

  double rootTop(WidgetTester tester) =>
      tester.getTopLeft(bubbleOf(rootIndex)).dy;

  /// Scrolls up into the history until the thread root is in the lower half
  /// of the screen, away from where the viewport anchors by default.
  Future<void> scrollRootIntoView(WidgetTester tester) async {
    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    while (threadSummary.evaluate().isEmpty ||
        tester.getTopLeft(threadSummary).dy < 500) {
      position.jumpTo(position.pixels + 200);
      await tester.pumpAndSettle();
    }
  }

  testWidgets('opening the thread pane keeps the root in place', (
    tester,
  ) async {
    await pumpPage(tester);
    await scrollRootIntoView(tester);
    final before = rootTop(tester);

    await tester.tap(threadSummary);
    await tester.pump();

    expect(find.byType(ChatRoomPage), findsNWidgets(2));
    expect(rootTop(tester), moreOrLessEquals(before, epsilon: 1));
    await tester.pumpAndSettle();
    expect(rootTop(tester), moreOrLessEquals(before, epsilon: 1));
  });

  testWidgets('closing the thread pane keeps the root in place', (
    tester,
  ) async {
    await pumpPage(tester);
    await scrollRootIntoView(tester);
    await tester.tap(threadSummary);
    await tester.pumpAndSettle();
    final before = rootTop(tester);

    await tester.tap(
      find.descendant(
        of: find.byType(ChatRoomPage).last,
        matching: find.byIcon(Icons.close),
      ),
    );
    await tester.pump();

    // The pane is still sliding out over the room, which has its whole
    // width back already.
    expect(rootTop(tester), moreOrLessEquals(before, epsilon: 1));
    await tester.pumpAndSettle();
    expect(find.byType(ChatRoomPage), findsOneWidget);
    expect(rootTop(tester), moreOrLessEquals(before, epsilon: 1));
  });

  testWidgets('sending in the thread pane leaves the room timeline in place', (
    tester,
  ) async {
    replies = 40;
    await pumpPage(tester);
    await scrollRootIntoView(tester);
    await tester.tap(threadSummary);
    await tester.pumpAndSettle();

    final pane = find.byType(ChatRoomPage).last;
    final paneList = find
        .descendant(of: pane, matching: find.byType(Scrollable))
        .first;
    final panePosition = tester.state<ScrollableState>(paneList).position;
    panePosition.jumpTo(600);
    await tester.pumpAndSettle();
    final rootBefore = rootTop(tester);

    await tester.enterText(
      find.descendant(of: pane, matching: find.byType(TextField)),
      'in the thread',
    );
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: pane,
        matching: find.byIcon(Icons.arrow_upward_rounded),
      ),
    );
    await tester.pumpAndSettle();

    expect(panePosition.pixels, panePosition.minScrollExtent);
    expect(rootTop(tester), moreOrLessEquals(rootBefore, epsilon: 1));
  });

  testWidgets('at the newest message the timeline stays at the bottom', (
    tester,
  ) async {
    rootIndex = 78;
    await pumpPage(tester);
    final listBottom = tester.getBottomLeft(find.byType(Scrollable).first).dy;
    double newestBottom() => tester.getBottomLeft(bubbleOf(79)).dy;
    final gapBefore = listBottom - newestBottom();

    await tester.tap(threadSummary);
    await tester.pumpAndSettle();

    expect(find.byType(ChatRoomPage), findsNWidgets(2));
    expect(
      listBottom - newestBottom(),
      moreOrLessEquals(gapBefore, epsilon: 1),
    );
  });
}
