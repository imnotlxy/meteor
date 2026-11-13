import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/thread_pane_slide.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/veil_transition.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!page-motion:localhost';

/// One frame of a 60Hz display, to step through a transition.
const _frame = Duration(milliseconds: 16);

final l10n = lookupAppLocalizations(const Locale('en'));

ChatMessage _message(
  int index, {
  ChatThreadSummary? threadSummary,
  int extraLines = 0,
  int headings = 0,
}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@bob:localhost',
  senderName: 'Bob',
  body: 'Message $index.${'\nmore' * extraLines}${'\nHeading' * headings}',
  formattedBody: headings == 0
      ? null
      : 'Message $index.${'<h1>Heading</h1>' * headings}',
  timestamp: DateTime(2026, 11, 13, 12, index ~/ 60, index % 60),
  threadSummary: threadSummary,
);

/// The text of the message [index], wherever it is.
Finder _text(int index) =>
    find.textContaining('Message $index.', findRichText: true);

List<ChatMessage> _messages(int count) => [
  for (var index = 0; index < count; index++) _message(index),
];

Map<String, Object?> _pinnedJson(int index, {String? eventId}) => {
  'eventId': eventId ?? '\$pin$index',
  'isRedacted': false,
  'message': {
    'id': eventId ?? '\$pin$index',
    'content': {'kind': 'text'},
    'senderId': '@alice:localhost',
    'senderName': 'Alice',
    'body': 'Pin $index',
    'timestampMillis': index,
    'isMe': false,
    'isHighlighted': false,
    'canDelete': false,
    'canEdit': false,
    'canForward': false,
    'isPinned': true,
    'canPin': false,
    'canReact': false,
    'isEdited': false,
    'reactions': <Object>[],
    'readReceipts': <Object>[],
  },
};

Finder _pinText(int index) => find.text('Alice: Pin $index');

double _opacityOf(WidgetTester tester, Finder finder) => tester
    .widget<FadeTransition>(
      find.ancestor(of: finder, matching: find.byType(FadeTransition)).first,
    )
    .opacity
    .value;

Rect _pinSegment(WidgetTester tester) =>
    tester.getRect(find.byKey(const ValueKey('selected-pin-segment')));

Finder get _composeBar => find.byType(ComposeBar, skipOffstage: false);

Finder get _composeCollapse =>
    find.ancestor(of: _composeBar, matching: find.byType(MotionCollapse));

Finder get _roomList => find.byType(MessageList).first;

/// How much of the list shows: nothing while it is held back, else the
/// opacity it fades in with.
double _listShown(WidgetTester tester) {
  final visibility = tester.widget<Visibility>(
    find.ancestor(of: _roomList, matching: find.byType(Visibility)).first,
  );
  if (!visibility.visible) {
    return 0;
  }
  return find
      .ancestor(of: _roomList, matching: find.byType(FadeTransition))
      .evaluate()
      .map((element) => (element.widget as FadeTransition).opacity.value)
      .fold(1.0, (shown, opacity) => shown * opacity);
}

/// The messages of the room's list that show, as far as any of it shows.
List<int> _shownMessages(WidgetTester tester, Iterable<int> among) {
  final list = tester.getRect(_roomList);
  return [
    for (final index in among)
      if (_text(index).evaluate().isNotEmpty &&
          list.overlaps(tester.getRect(_text(index).first)))
        index,
  ];
}

/// Steps through [frames] frames and checks that whatever shows of the list
/// shows [target], and stays put meanwhile, before it fully shows.
Future<void> _expectShownOnlyAt(
  WidgetTester tester,
  int target, {
  required Iterable<int> among,
  int frames = 40,
  bool isReduced = false,
}) async {
  List<int>? placed;
  Rect? targetPlace;
  var sawFading = false;
  for (var frame = 0; frame < frames; frame++) {
    await tester.pump(_frame);
    final shown = _listShown(tester);
    // ignore: avoid_print
    print(
      'DBG frame $frame shown $shown ${_text(target).evaluate().isEmpty ? null : tester.getRect(_text(target).first)}',
    );
    if (shown == 0) {
      continue;
    }
    final messages = _shownMessages(tester, among);
    expect(messages, contains(target), reason: 'frame $frame');
    placed ??= messages;
    expect(messages, placed, reason: 'frame $frame');
    final targetRect = tester.getRect(_text(target).first);
    targetPlace ??= targetRect;
    expect(targetRect, targetPlace, reason: 'frame $frame');
    sawFading |= shown < 1;
  }
  expect(_listShown(tester), 1);
  expect(sawFading, !isReduced);
}

void main() {
  setUp(() {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    clearTimelineCaches();
  });

  /// What the page is told about reduced motion, to change it while open.
  late ValueNotifier<bool> isMotionReduced;

  Future<void> openRoom(
    WidgetTester tester, {
    required ChatTimelineFactory timelineFactory,
    bool reducedMotion = false,
    Size size = const Size(600, 900),
    bool settle = true,
    String? initialJumpEventId,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    isMotionReduced = ValueNotifier(reducedMotion);
    addTearDown(isMotionReduced.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ValueListenableBuilder(
            valueListenable: isMotionReduced,
            builder: (context, isReduced, _) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(disableAnimations: isReduced),
              child: ChatRoomPage(
                roomId: _roomId,
                roomName: 'Room',
                initialJumpEventId: initialJumpEventId,
                timelineFactory: timelineFactory,
              ),
            ),
          ),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    }
  }

  ChatTimelineFactory onlyLive(ChatTimelineSource live) =>
      (roomId, {threadRootEventId, focusedEventId}) => live;

  group('the pinned banner', () {
    setUp(() {
      MeteorNative.instanceForTesting = FakeNative(
        responses: {
          ...chatRoomResponses,
          'pinned_messages': {
            'roomId': _roomId,
            'canPin': false,
            'isLoading': false,
            'messages': [
              for (var index = 0; index < 3; index++) _pinnedJson(index),
            ],
          },
        },
      );
    });

    testWidgets('rolls its text over to the next pin while the highlight '
        'slides down', (tester) async {
      await openRoom(tester, timelineFactory: onlyLive(FakeTimeline()));
      // Newest pin first.
      expect(_pinText(2), findsOneWidget);
      final firstSegment = _pinSegment(tester);
      final settledTop = tester.getTopLeft(_pinText(2)).dy;

      await tester.tap(_pinText(2));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));

      final incoming = _opacityOf(tester, _pinText(1));
      final outgoing = _opacityOf(tester, _pinText(2));
      expect(incoming, inExclusiveRange(0, 1));
      expect(outgoing, inExclusiveRange(0, 1));
      // The new line rises into place from below as the old one rises away.
      expect(
        tester.getTopLeft(_pinText(1)).dy,
        inExclusiveRange(settledTop, settledTop + 8),
      );
      expect(
        tester.getTopLeft(_pinText(2)).dy,
        inExclusiveRange(settledTop - 8, settledTop),
      );
      final sliding = _pinSegment(tester);
      expect(sliding.top, greaterThan(firstSegment.top));
      expect(sliding.top, lessThan(firstSegment.bottom + 2));
      expect(sliding.height, firstSegment.height);

      await tester.pump(const Duration(milliseconds: 100));
      expect(_pinText(2), findsNothing);
      expect(_opacityOf(tester, _pinText(1)), 1);
      expect(tester.getTopLeft(_pinText(1)).dy, settledTop);
      expect(_pinSegment(tester).top, firstSegment.bottom + 2);
    });

    testWidgets('changes at once under reduced motion', (tester) async {
      await openRoom(
        tester,
        timelineFactory: onlyLive(FakeTimeline()),
        reducedMotion: true,
      );
      final firstSegment = _pinSegment(tester);
      final settledTop = tester.getTopLeft(_pinText(2)).dy;

      await tester.tap(_pinText(2));
      await tester.pump();

      expect(_pinText(2), findsNothing);
      expect(_opacityOf(tester, _pinText(1)), 1);
      expect(tester.getTopLeft(_pinText(1)).dy, settledTop);
      expect(_pinSegment(tester).top, firstSegment.bottom + 2);
    });

    testWidgets('ends a roll under way once motion is reduced', (tester) async {
      await openRoom(tester, timelineFactory: onlyLive(FakeTimeline()));
      final firstSegment = _pinSegment(tester);
      final settledTop = tester.getTopLeft(_pinText(2)).dy;

      await tester.tap(_pinText(2));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(_opacityOf(tester, _pinText(1)), inExclusiveRange(0, 1));
      isMotionReduced.value = true;
      await tester.pump();

      expect(_pinText(2), findsNothing);
      expect(_opacityOf(tester, _pinText(1)), 1);
      expect(tester.getTopLeft(_pinText(1)).dy, settledTop);
      expect(_pinSegment(tester).top, firstSegment.bottom + 2);
    });
  });

  group('a thread opened beside the room', () {
    const wide = Size(1100, 900);

    ChatMessage threadRoot(int index) =>
        _message(index, threadSummary: const ChatThreadSummary(replyCount: 2));

    ChatTimelineFactory roomWithThread(FakeTimeline live) {
      final thread = FakeTimeline(messages: [_message(100)]);
      return (roomId, {threadRootEventId, focusedEventId}) =>
          threadRootEventId == null ? live : thread;
    }

    /// A message that takes more lines the narrower the room is.
    ChatMessage rewrapping(int index) => ChatMessage(
      id: 'id$index',
      eventId: '\$event$index',
      senderId: '@bob:localhost',
      senderName: 'Bob',
      body: 'Message $index.${' wrapping' * 30}',
      timestamp: DateTime(2026, 11, 13, 12, 0, index),
    );

    /// Rewrapping rows between the root and where the list would otherwise
    /// hold still, near its top.
    final rootAfterRewrapping = [
      ..._messages(26),
      for (var index = 26; index < 30; index++) rewrapping(index),
      threadRoot(30),
      _message(31),
      _message(32),
    ];

    final pane = find.byType(ThreadPaneSlide);
    final paneContent = find.descendant(
      of: pane,
      matching: find.byType(ChatRoomPage),
    );

    /// How far the pane, with the divider on its edge, is from its place.
    double paneAway(WidgetTester tester) =>
        tester
            .getTopLeft(
              find.descendant(of: pane, matching: find.byType(VerticalDivider)),
            )
            .dx -
        tester.getTopLeft(pane).dx;

    /// Scrolls the room away from its newest message, which the room keeps
    /// at the bottom instead of keeping the root in place.
    Future<void> scrollUp(WidgetTester tester) async {
      await tester.drag(_roomList, const Offset(0, 120));
      await tester.pumpAndSettle();
    }

    Future<void> tapReplies(WidgetTester tester) async {
      await tester.tap(find.textContaining('2 replies', findRichText: true));
      await tester.pump();
    }

    Future<void> tapClose(WidgetTester tester) async {
      await tester.tap(find.byTooltip(l10n.chatHeaderCloseThread));
      await tester.pump();
    }

    Future<void> openThread(WidgetTester tester, FakeTimeline live) async {
      await openRoom(tester, timelineFactory: roomWithThread(live), size: wide);
      await tapReplies(tester);
      await tester.pumpAndSettle();
    }

    testWidgets('slides in from the end while the room takes its new width '
        'at once and keeps the root in place', (tester) async {
      final live = FakeTimeline(messages: rootAfterRewrapping);
      await openRoom(tester, timelineFactory: roomWithThread(live), size: wide);
      await scrollUp(tester);
      final rootText = _text(30);
      final rootTop = tester.getTopLeft(rootText).dy;
      final rewrappingHeight = tester.getSize(_text(29)).height;

      await tapReplies(tester);
      final roomWidth = tester.getSize(_roomList).width;
      expect(tester.getTopLeft(rootText).dy, rootTop);
      expect(tester.getSize(_text(29)).height, greaterThan(rewrappingHeight));
      final paneBox = tester.getRect(pane);
      expect(roomWidth, wide.width - paneBox.width);
      expect(paneBox.right, wide.width);
      // It starts out of sight, beyond the end of the row.
      expect(paneAway(tester), paneBox.width);

      final away = <double>[];
      for (
        var elapsed = Duration.zero;
        elapsed < Durations.medium2;
        elapsed += _frame
      ) {
        await tester.pump(_frame);
        away.add(paneAway(tester));
        // Only the pane's paint moves; the room is laid out once.
        expect(tester.getSize(_roomList).width, roomWidth);
        expect(tester.getTopLeft(rootText).dy, rootTop);
        expect(tester.getSize(paneContent).width, paneBox.width - 1);
      }
      // A gentle first frame, which is often a long one, so the pane does
      // not seem to jump in; then the way is spread over many frames, each
      // closer than the last.
      expect(away[0], greaterThan(paneBox.width * 0.9));
      expect(
        away[2],
        inExclusiveRange(paneBox.width * 0.4, paneBox.width * 0.8),
      );
      expect(
        away[5],
        inExclusiveRange(paneBox.width * 0.15, paneBox.width * 0.45),
      );
      for (var index = 1; index < away.length; index++) {
        expect(away[index], lessThanOrEqualTo(away[index - 1]));
      }
      expect(away.last, 0);
      expect(tester.getRect(pane), paneBox);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('is opaque all the way in', (tester) async {
      final live = FakeTimeline(messages: [..._messages(5), threadRoot(5)]);
      await openRoom(tester, timelineFactory: roomWithThread(live), size: wide);

      await tapReplies(tester);
      await tester.pump(const Duration(milliseconds: 50));

      expect(paneAway(tester), greaterThan(0));
      // Nothing between the slide and the pane fades it.
      final slide = tester.element(pane);
      final fades = find
          .ancestor(
            of: paneContent,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Opacity ||
                  widget is FadeTransition ||
                  widget is VeilTransition,
            ),
          )
          .evaluate()
          .where((fade) {
            var isInside = false;
            fade.visitAncestorElements((ancestor) {
              isInside = ancestor == slide;
              return !isInside;
            });
            return isInside;
          });
      expect(fades, isEmpty);
    });

    testWidgets('is simply there under reduced motion', (tester) async {
      final live = FakeTimeline(messages: [..._messages(5), threadRoot(5)]);
      await openRoom(
        tester,
        timelineFactory: roomWithThread(live),
        size: wide,
        reducedMotion: true,
      );

      await tapReplies(tester);

      expect(paneAway(tester), 0);
    });

    testWidgets('ends its entrance at once when motion is reduced '
        'meanwhile', (tester) async {
      final live = FakeTimeline(messages: [..._messages(5), threadRoot(5)]);
      await openRoom(tester, timelineFactory: roomWithThread(live), size: wide);

      await tapReplies(tester);
      await tester.pump(const Duration(milliseconds: 40));
      expect(paneAway(tester), greaterThan(0));
      isMotionReduced.value = true;
      await tester.pump();

      expect(paneAway(tester), 0);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('is simply there when the window widens again', (tester) async {
      final live = FakeTimeline(messages: [..._messages(5), threadRoot(5)]);
      await openThread(tester, live);

      tester.view.physicalSize = const Size(700, 900);
      await tester.pumpAndSettle();
      expect(pane, findsNothing);
      tester.view.physicalSize = wide;
      await tester.pump();

      expect(paneAway(tester), 0);
    });

    testWidgets('slides out over the room, which takes its whole width at '
        'once and keeps the root in place', (tester) async {
      final live = FakeTimeline(messages: rootAfterRewrapping);
      await openRoom(tester, timelineFactory: roomWithThread(live), size: wide);
      await scrollUp(tester);
      await tapReplies(tester);
      await tester.pumpAndSettle();
      final rootText = _text(30);
      final rootTop = tester.getTopLeft(rootText).dy;
      final rewrappingHeight = tester.getSize(_text(29)).height;
      final paneBox = tester.getRect(pane);

      await tapClose(tester);
      expect(tester.getSize(_text(29)).height, lessThan(rewrappingHeight));
      expect(tester.getSize(_roomList).width, wide.width);
      expect(tester.getTopLeft(rootText).dy, rootTop);
      // Still in place, over the room's end.
      expect(tester.getRect(pane), paneBox);
      expect(paneAway(tester), 0);

      final away = <double>[];
      for (
        var elapsed = Duration.zero;
        elapsed < Durations.medium1;
        elapsed += _frame
      ) {
        await tester.pump(_frame);
        if (pane.evaluate().isEmpty) {
          break;
        }
        away.add(paneAway(tester));
        expect(tester.getSize(_roomList).width, wide.width);
        expect(tester.getTopLeft(rootText).dy, rootTop);
      }
      // Accelerating away: a slow start, the most of the way at the end.
      final middle = away[away.length ~/ 2];
      expect(middle, inExclusiveRange(0, paneBox.width / 2));
      expect(away[away.length - 2], greaterThan(paneBox.width / 2));
      for (var index = 1; index < away.length; index++) {
        expect(away[index], greaterThanOrEqualTo(away[index - 1]));
      }

      await tester.pump();
      expect(pane, findsNothing);
      expect(tester.getSize(_roomList).width, wide.width);
      expect(tester.getTopLeft(rootText).dy, rootTop);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('takes no input while it slides out', (tester) async {
      final live = FakeTimeline(messages: [..._messages(5), threadRoot(5)]);
      await openThread(tester, live);

      await tapClose(tester);
      await tester.pump(const Duration(milliseconds: 60));

      expect(pane, findsOneWidget);
      expect(
        find.byTooltip(l10n.chatHeaderCloseThread).hitTestable(),
        findsNothing,
      );
      expect(
        tester
            .widget<ExcludeFocus>(
              find
                  .ancestor(
                    of: paneContent,
                    matching: find.byType(ExcludeFocus),
                  )
                  .first,
            )
            .excluding,
        isTrue,
      );
    });

    testWidgets('closes at once under reduced motion', (tester) async {
      final live = FakeTimeline(messages: rootAfterRewrapping);
      await openRoom(
        tester,
        timelineFactory: roomWithThread(live),
        size: wide,
        reducedMotion: true,
      );
      await scrollUp(tester);
      await tapReplies(tester);
      await tester.pumpAndSettle();
      final rootText = _text(30);
      final rootTop = tester.getTopLeft(rootText).dy;

      await tapClose(tester);

      expect(pane, findsNothing);
      expect(tester.getSize(_roomList).width, wide.width);
      expect(tester.getTopLeft(rootText).dy, rootTop);
    });

    testWidgets('ends its leaving at once when motion is reduced meanwhile', (
      tester,
    ) async {
      final live = FakeTimeline(messages: [..._messages(5), threadRoot(5)]);
      await openThread(tester, live);

      await tapClose(tester);
      await tester.pump(const Duration(milliseconds: 100));
      expect(pane, findsOneWidget);
      isMotionReduced.value = true;
      await tester.pump();

      expect(pane, findsNothing);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('makes way for a thread opened while it slides out', (
      tester,
    ) async {
      final live = FakeTimeline(messages: [..._messages(5), threadRoot(5)]);
      await openThread(tester, live);

      await tapClose(tester);
      await tester.pump(const Duration(milliseconds: 100));
      await tapReplies(tester);

      expect(pane, findsOneWidget);
      expect(paneAway(tester), tester.getSize(pane).width);
      await tester.pumpAndSettle();
      expect(paneAway(tester), 0);
      expect(
        find.byTooltip(l10n.chatHeaderCloseThread).hitTestable(),
        findsOneWidget,
      );
    });
  });

  group('the composer', () {
    Future<void> startSelecting(WidgetTester tester) async {
      await tester.longPress(_text(29));
      await tester.pumpAndSettle();
      await tester.tap(find.text('More'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.messageActionSelect));
      await tester.pump();
    }

    double collapseHeight(WidgetTester tester) =>
        tester.getSize(_composeCollapse).height;

    double composerOpacity(WidgetTester tester) => tester
        .widget<FadeTransition>(
          find
              .descendant(
                of: _composeCollapse,
                matching: find.byType(FadeTransition),
              )
              .first,
        )
        .opacity
        .value;

    /// How far the newest message is from the bottom of the list.
    double newestGap(WidgetTester tester) =>
        tester.getBottomLeft(_roomList).dy - tester.getBottomLeft(_text(29)).dy;

    testWidgets('closes as the selection starts while the newest message '
        'stays at the bottom, and keeps the draft', (tester) async {
      await openRoom(
        tester,
        timelineFactory: onlyLive(FakeTimeline(messages: _messages(30))),
      );
      await tester.enterText(find.byType(TextField), 'half a thought');
      await tester.pump();
      final fullHeight = collapseHeight(tester);
      final gap = newestGap(tester);

      await startSelecting(tester);
      await tester.pump(const Duration(milliseconds: 80));
      expect(collapseHeight(tester), inExclusiveRange(0, fullHeight));
      expect(composerOpacity(tester), inExclusiveRange(0, 1));
      expect(newestGap(tester), moreOrLessEquals(gap));
      // On its way out it no longer answers.
      final field = tester.renderObject(find.byType(EditableText));
      final hits = HitTestResult();
      WidgetsBinding.instance.hitTestInView(
        hits,
        tester.getCenter(find.byType(EditableText)),
        tester.view.viewId,
      );
      expect(hits.path.map((entry) => entry.target), isNot(contains(field)));
      await tester.tap(find.byType(TextField), warnIfMissed: false);
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isFalse,
      );

      await tester.pump(const Duration(milliseconds: 150));
      expect(collapseHeight(tester), 0);
      expect(find.byType(ComposeBar), findsNothing);
      expect(newestGap(tester), moreOrLessEquals(gap));

      await tester.tap(find.byTooltip(l10n.selectionExit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      expect(collapseHeight(tester), inExclusiveRange(0, fullHeight));
      expect(composerOpacity(tester), inExclusiveRange(0, 1));
      expect(newestGap(tester), moreOrLessEquals(gap));

      await tester.pumpAndSettle();
      expect(collapseHeight(tester), fullHeight);
      expect(find.text('half a thought'), findsOneWidget);
      expect(newestGap(tester), moreOrLessEquals(gap));
    });

    testWidgets('closes and opens at once under reduced motion', (
      tester,
    ) async {
      await openRoom(
        tester,
        timelineFactory: onlyLive(FakeTimeline(messages: _messages(30))),
        reducedMotion: true,
      );
      final fullHeight = collapseHeight(tester);

      await startSelecting(tester);
      expect(collapseHeight(tester), 0);
      expect(find.byType(ComposeBar), findsNothing);

      await tester.tap(find.byTooltip(l10n.selectionExit));
      await tester.pump();
      expect(collapseHeight(tester), fullHeight);
      expect(composerOpacity(tester), 1);
    });

    testWidgets('ends its closing at once when motion is reduced meanwhile', (
      tester,
    ) async {
      await openRoom(
        tester,
        timelineFactory: onlyLive(FakeTimeline(messages: _messages(30))),
      );

      await startSelecting(tester);
      await tester.pump(const Duration(milliseconds: 50));
      isMotionReduced.value = true;
      await tester.pump();

      expect(collapseHeight(tester), 0);
      expect(find.byType(ComposeBar), findsNothing);
    });
  });

  group('the timeline placed where the room opens', () {
    // Headings are taller than the list estimates for rows not laid out
    // yet, so the rows jumped to (5 and 45) only show whole after a second
    // go, once they got measured.
    final older = [
      for (var index = 0; index < 200; index++)
        _message(index, headings: index % 5 == 0 ? 12 : 0),
    ];
    final newer = [for (var index = 200; index < 260; index++) _message(index)];
    final all = [for (var index = 0; index < 260; index++) index];

    ChatTimelineFactory withFocused(FakeTimeline live) =>
        (roomId, {threadRootEventId, focusedEventId}) => focusedEventId == null
        ? live
        : FakeTimeline(messages: older, focusedEventId: focusedEventId);

    testWidgets('at a loaded message shows it without scrolling there', (
      tester,
    ) async {
      await openRoom(
        tester,
        timelineFactory: onlyLive(FakeTimeline(messages: [...older, ...newer])),
        initialJumpEventId: r'$event45',
        settle: false,
      );

      await _expectShownOnlyAt(tester, 45, among: all);
    });

    testWidgets('at a message still to load shows nothing of the newest '
        'first', (tester) async {
      final opening = Completer<FocusedTimelineOpening>();
      await openRoom(
        tester,
        timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
            focusedEventId == null
            ? FakeTimeline(messages: newer)
            : FakeTimeline(
                messages: older,
                focusedEventId: focusedEventId,
                onOpen: () => opening.future,
              ),
        initialJumpEventId: r'$event5',
        settle: false,
      );

      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(_frame);
        expect(_listShown(tester), 0, reason: 'frame $frame');
      }
      opening.complete(const FocusedTimelineOpening());
      await _expectShownOnlyAt(tester, 5, among: all);
    });

    testWidgets('at a message still to load shows at once under reduced '
        'motion', (tester) async {
      await openRoom(
        tester,
        timelineFactory: withFocused(FakeTimeline(messages: newer)),
        initialJumpEventId: r'$event5',
        reducedMotion: true,
        settle: false,
      );

      await _expectShownOnlyAt(tester, 5, among: all, isReduced: true);
    });

    testWidgets('a jump to a message still to load shows nothing of where '
        'its messages end first', (tester) async {
      MeteorNative.instanceForTesting = FakeNative(
        responses: {
          ...chatRoomResponses,
          'pinned_messages': {
            'roomId': _roomId,
            'canPin': false,
            'isLoading': false,
            'messages': [_pinnedJson(5, eventId: r'$event5')],
          },
        },
      );
      await openRoom(
        tester,
        timelineFactory: withFocused(FakeTimeline(messages: newer)),
      );
      expect(_listShown(tester), 1);

      await tester.tap(_pinText(5));
      await _expectShownOnlyAt(tester, 5, among: all);
    });

    FakeTimeline unreadRoom() =>
        FakeTimeline(messages: _messages(60), readMarkerMessageId: 'id30');

    final divider = find.text(l10n.messageListNewMessages);

    testWidgets('fades in only once it is in place', (tester) async {
      await openRoom(
        tester,
        timelineFactory: onlyLive(unreadRoom()),
        settle: false,
      );

      Rect? placed;
      var sawFading = false;
      for (var frame = 0; frame < 60; frame++) {
        await tester.pump(_frame);
        final shown = _listShown(tester);
        if (shown == 0) {
          continue;
        }
        // Whatever shows of it shows the place it opens at.
        expect(divider, findsOneWidget);
        final dividerRect = tester.getRect(divider);
        placed ??= dividerRect;
        expect(dividerRect, placed);
        sawFading |= shown < 1;
      }
      expect(placed, isNotNull);
      expect(placed!.top, lessThan(tester.getRect(_roomList).top + 60));
      expect(sawFading, isTrue);
    });

    testWidgets('shows at once under reduced motion', (tester) async {
      await openRoom(
        tester,
        timelineFactory: onlyLive(unreadRoom()),
        reducedMotion: true,
        settle: false,
      );

      for (var frame = 0; frame < 60; frame++) {
        await tester.pump(_frame);
        final shown = _listShown(tester);
        expect(shown, anyOf(0, 1));
        if (shown == 1) {
          expect(
            tester.getRect(divider).top,
            lessThan(tester.getRect(_roomList).top + 60),
          );
        }
      }
      expect(_listShown(tester), 1);
    });
  });
}
