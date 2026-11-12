import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!motion:localhost';
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

ChatMessage _message(
  String id, {
  bool isMe = false,
  List<ChatMessageReaction> reactions = const [],
}) => ChatMessage(
  id: id,
  eventId: '\$$id',
  senderId: isMe ? '@me:localhost' : '@$id:localhost',
  senderName: isMe ? 'Me' : 'User $id',
  body: 'Body of $id',
  isMe: isMe,
  reactions: reactions,
  timestamp: DateTime(2026, 1, 1, 10),
);

const _thumbsUp = ChatMessageReaction(key: '👍', count: 1);
const _heart = ChatMessageReaction(key: '❤️', count: 2);
const _myHeart = ChatMessageReaction(key: '❤️', count: 3, isMe: true);

final _first = _message('first');
final _second = _message('second');
final _third = _message('third');

List<ChatMessage> _history(int count) => [
  for (var index = 0; index < count; index++) _message('old$index'),
];

Finder _row(String id) => find.byKey(ValueKey('selectable-$id'));

bool _isOnScreen(WidgetTester tester, String id) =>
    _row(id).evaluate().isNotEmpty &&
    tester.getRect(find.byType(MessageList)).overlaps(tester.getRect(_row(id)));

/// The transition around the row of [id], or null for a row that was built
/// without one.
FadeTransition? _entrance(WidgetTester tester, String id) {
  final entrance = tester.element(
    find.ancestor(of: _row(id), matching: find.byType(MessageRowEntrance)),
  );
  Widget? child;
  entrance.visitChildren((element) => child = element.widget);
  return switch (child) {
    final FadeTransition transition => transition,
    _ => null,
  };
}

double _riseLeft(WidgetTester tester, String id) => tester
    .widget<Transform>(
      find
          .descendant(
            of: find.ancestor(
              of: _row(id),
              matching: find.byType(MessageRowEntrance),
            ),
            matching: find.byType(Transform),
          )
          .first,
    )
    .transform
    .getTranslation()
    .y;

Finder _chip(String key) => find.byKey(ValueKey<String>(key));

ScaleTransition _chipScale(WidgetTester tester, String key) =>
    tester.widget<ScaleTransition>(
      find
          .descendant(of: _chip(key), matching: find.byType(ScaleTransition))
          .first,
    );

double _chipOpacity(WidgetTester tester, String key) => tester
    .widget<FadeTransition>(
      find
          .descendant(of: _chip(key), matching: find.byType(FadeTransition))
          .first,
    )
    .opacity
    .value;

Color? _chipColor(WidgetTester tester, String key) => tester
    .widget<Material>(
      find.descendant(of: _chip(key), matching: find.byType(Material)).first,
    )
    .color;

Finder _replyPreview(String id) => find.text('Replying to User $id');

double _previewStripHeight(WidgetTester tester) => tester
    .getSize(
      find.byWidgetPredicate(
        (widget) => widget is MotionReveal && widget.pace == RevealPace.strip,
      ),
    )
    .height;

void main() {
  setUp(() {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, (call) async => null);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, null);
    MeteorNative.instanceForTesting = null;
    clearTimelineCaches();
  });

  /// What the page is told about reduced motion, to change it while open.
  late ValueNotifier<bool> isMotionReduced;

  Future<FakeTimeline> openRoom(
    WidgetTester tester, {
    required List<ChatMessage> messages,
    bool reducedMotion = false,
  }) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(messages: messages);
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
                timelineFactory: (
                  roomId, {
                  threadRootEventId,
                  focusedEventId,
                }) => timeline,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return timeline;
  }

  /// Hands the page a new snapshot and builds it, without letting time pass.
  Future<void> deliver(
    WidgetTester tester,
    FakeTimeline timeline,
    List<ChatMessage> messages,
  ) async {
    timeline.replaceMessages(messages);
    await tester.idle();
    await tester.pump();
  }

  Future<void> replyTo(WidgetTester tester, String id) async {
    await tester.longPress(find.textContaining('Body of $id').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pump();
  }

  group('a new message', () {
    testWidgets('eases in below the others while the newest are followed', (
      tester,
    ) async {
      final timeline = await openRoom(tester, messages: [_first, _second]);
      final secondTop = tester.getTopLeft(_row('second')).dy;
      expect(_entrance(tester, 'second'), isNull);

      await deliver(tester, timeline, [_first, _second, _third]);
      await tester.pump();
      final settledTop = tester.getTopLeft(_row('second')).dy;
      expect(settledTop, lessThan(secondTop));
      final rowHeight = tester.getSize(_row('third')).height;

      await tester.pump(const Duration(milliseconds: 30));
      expect(_entrance(tester, 'third')!.opacity.value, inExclusiveRange(0, 1));
      expect(
        _riseLeft(tester, 'third'),
        inExclusiveRange(0, MessageRowEntrance.rise),
      );
      // Only the paint moves: the rows are where they will stay.
      expect(tester.getTopLeft(_row('second')).dy, settledTop);
      expect(tester.getSize(_row('third')).height, rowHeight);
      expect(_entrance(tester, 'second'), isNull);

      await tester.pump(const Duration(milliseconds: 200));
      expect(_entrance(tester, 'third')!.opacity.value, 1);
      expect(_riseLeft(tester, 'third'), 0);
    });

    testWidgets('eases in when the one before it is read anew with it', (
      tester,
    ) async {
      final timeline = await openRoom(tester, messages: [_first, _second]);

      await deliver(tester, timeline, [_first, _message('second'), _third]);
      await tester.pump(const Duration(milliseconds: 30));

      expect(_entrance(tester, 'third')!.opacity.value, inExclusiveRange(0, 1));
      expect(_entrance(tester, 'second'), isNull);
    });

    testWidgets('is simply there when it takes the place of another', (
      tester,
    ) async {
      final timeline = await openRoom(tester, messages: [_first, _second]);

      await deliver(tester, timeline, [_second, _third, _message('fourth')]);
      await tester.pump(const Duration(milliseconds: 30));

      expect(_entrance(tester, 'fourth'), isNull);
    });

    testWidgets('of the user eases in as well', (tester) async {
      final timeline = await openRoom(tester, messages: [_first]);

      await deliver(tester, timeline, [_first, _message('mine', isMe: true)]);
      await tester.pump(const Duration(milliseconds: 30));

      expect(_entrance(tester, 'mine')!.opacity.value, inExclusiveRange(0, 1));
    });

    testWidgets('does not ease in again once its row is rebuilt', (
      tester,
    ) async {
      final timeline = await openRoom(tester, messages: [_first]);
      await deliver(tester, timeline, [_first, _second]);
      await tester.pump(const Duration(milliseconds: 30));
      final midway = _entrance(tester, 'second')!.opacity.value;

      await deliver(tester, timeline, [
        _first,
        _message('second', reactions: const [_thumbsUp]),
      ]);
      await tester.pump(const Duration(milliseconds: 30));

      expect(_entrance(tester, 'second')!.opacity.value, greaterThan(midway));
      await tester.pumpAndSettle();
      expect(_entrance(tester, 'second')!.opacity.value, 1);
    });

    testWidgets('is simply there when several arrive at once', (tester) async {
      final timeline = await openRoom(tester, messages: [_first]);

      await deliver(tester, timeline, [_first, _second, _third]);

      expect(_entrance(tester, 'second'), isNull);
      expect(_entrance(tester, 'third'), isNull);
    });

    testWidgets('is simply there when the room opens', (tester) async {
      await openRoom(tester, messages: [_first, _second]);

      expect(_entrance(tester, 'first'), isNull);
      expect(_entrance(tester, 'second'), isNull);
    });

    testWidgets('is simply there for who reads older messages, also once '
        'they jump down to it', (tester) async {
      final history = _history(40);
      final timeline = await openRoom(tester, messages: history);
      await tester.drag(find.byType(MessageList), const Offset(0, 1600));
      await tester.pumpAndSettle();

      await deliver(tester, timeline, [...history, _third]);
      await tester.pumpAndSettle();
      expect(_isOnScreen(tester, 'third'), isFalse);

      await tester.tap(find.byTooltip('Scroll to bottom'));
      await tester.pumpAndSettle();
      expect(_isOnScreen(tester, 'third'), isTrue);
      expect(_entrance(tester, 'third'), isNull);
    });

    testWidgets('is simply there below who scrolled up a little', (
      tester,
    ) async {
      final history = _history(40);
      final timeline = await openRoom(tester, messages: history);
      await tester.drag(find.byType(MessageList), const Offset(0, 150));
      await tester.pumpAndSettle();

      await deliver(tester, timeline, [...history, _third]);

      expect(_row('third'), findsOneWidget);
      expect(_entrance(tester, 'third'), isNull);
    });

    testWidgets('that eased in is simply there when it is scrolled back to', (
      tester,
    ) async {
      final history = _history(40);
      final timeline = await openRoom(tester, messages: history);
      await deliver(tester, timeline, [...history, _third]);
      expect(_entrance(tester, 'third'), isNotNull);
      await tester.pumpAndSettle();

      await tester.drag(find.byType(MessageList), const Offset(0, 1600));
      await tester.pumpAndSettle();
      expect(_row('third'), findsNothing);
      await tester.tap(find.byTooltip('Scroll to bottom'));
      await tester.pumpAndSettle();

      expect(_isOnScreen(tester, 'third'), isTrue);
      expect(_entrance(tester, 'third'), isNull);
    });

    testWidgets('is the only one to ease in when history loads as well', (
      tester,
    ) async {
      final timeline = await openRoom(tester, messages: [_second]);

      await deliver(tester, timeline, [_first, _second]);

      expect(_entrance(tester, 'first'), isNull);
      expect(_entrance(tester, 'second'), isNull);
    });

    testWidgets('is simply there under reduced motion', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [_first],
        reducedMotion: true,
      );

      await deliver(tester, timeline, [_first, _second]);

      expect(_entrance(tester, 'second')?.opacity.value ?? 1, 1);
      expect(_riseLeft(tester, 'second'), 0);
    });
  });

  group('a new message that eases in', () {
    testWidgets('is in place at once when motion is reduced meanwhile', (
      tester,
    ) async {
      final timeline = await openRoom(tester, messages: [_first]);
      await deliver(tester, timeline, [_first, _second]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(_entrance(tester, 'second')!.opacity.value, lessThan(1));

      isMotionReduced.value = true;
      await tester.pump();
      expect(_entrance(tester, 'second')!.opacity.value, 1);
      expect(_riseLeft(tester, 'second'), 0);
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('does not come in again when motion is back after it was '
        'simply there', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [_first],
        reducedMotion: true,
      );
      await deliver(tester, timeline, [_first, _second]);
      await tester.pump();

      isMotionReduced.value = false;
      await tester.pump();
      expect(_entrance(tester, 'second')?.opacity.value ?? 1, 1);
      expect(_riseLeft(tester, 'second'), 0);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_entrance(tester, 'second')?.opacity.value ?? 1, 1);
      expect(_riseLeft(tester, 'second'), 0);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });

  group('a reaction', () {
    testWidgets('that is leaving is gone in its time whatever else changes '
        'meanwhile', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_thumbsUp, _heart]),
        ],
      );
      await deliver(tester, timeline, [
        _message('first', reactions: const [_heart]),
      ]);

      await tester.pump(const Duration(milliseconds: 50));
      await deliver(tester, timeline, [
        _message(
          'first',
          reactions: const [ChatMessageReaction(key: '❤️', count: 3)],
        ),
      ]);
      expect(_chip('👍'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 49));
      await deliver(tester, timeline, [
        _message(
          'first',
          reactions: const [ChatMessageReaction(key: '❤️', count: 4)],
        ),
      ]);
      expect(_chip('👍'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 2));
      await tester.pump();
      expect(_chip('👍'), findsNothing);
      expect(
        find.descendant(of: _chip('❤️'), matching: find.text('4')),
        findsOneWidget,
      );
    });

    testWidgets('is where it was going at once when motion is reduced '
        'meanwhile', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_thumbsUp]),
        ],
      );
      await deliver(tester, timeline, [
        _message('first', reactions: const [_heart]),
      ]);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_chip('👍'), findsOneWidget);
      expect(_chipScale(tester, '❤️').scale.value, lessThan(1));

      isMotionReduced.value = true;
      await tester.pump();
      expect(_chip('👍'), findsNothing);
      expect(_chipScale(tester, '❤️').scale.value, 1);
      expect(_chipOpacity(tester, '❤️'), 1);

      isMotionReduced.value = false;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(_chip('👍'), findsNothing);
      expect(_chipScale(tester, '❤️').scale.value, 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('the message comes with is simply there', (tester) async {
      final timeline = await openRoom(tester, messages: [_first]);

      await deliver(tester, timeline, [
        _first,
        _message('second', reactions: const [_thumbsUp]),
      ]);
      await tester.pump(const Duration(milliseconds: 30));

      expect(_chipScale(tester, '👍').scale.value, 1);
      expect(_chipOpacity(tester, '👍'), 1);
    });

    testWidgets('grows into place when it is added, the first one too', (
      tester,
    ) async {
      final timeline = await openRoom(tester, messages: [_first]);
      expect(_chip('👍'), findsNothing);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_thumbsUp]),
      ]);
      expect(_chipScale(tester, '👍').scale.value, 0.8);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_chipScale(tester, '👍').scale.value, inExclusiveRange(0.8, 1));
      expect(_chipOpacity(tester, '👍'), inExclusiveRange(0, 1));

      await deliver(tester, timeline, [
        _message('first', reactions: const [_thumbsUp, _heart]),
      ]);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_chipScale(tester, '❤️').scale.value, inExclusiveRange(0.8, 1));

      await tester.pump(const Duration(milliseconds: 151));
      await tester.pump();
      expect(_chipScale(tester, '👍').scale.value, 1);
      expect(_chipScale(tester, '❤️').scale.value, 1);
      expect(_chipOpacity(tester, '❤️'), 1);
    });

    testWidgets('shrinks away when it is taken back, and no longer answers', (
      tester,
    ) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_thumbsUp, _heart]),
        ],
      );

      await deliver(tester, timeline, [
        _message('first', reactions: const [_heart]),
      ]);
      await tester.pump(const Duration(milliseconds: 50));
      expect(_chipScale(tester, '👍').scale.value, inExclusiveRange(0.8, 1));
      expect(_chipOpacity(tester, '👍'), inExclusiveRange(0, 1));
      expect(_chipScale(tester, '❤️').scale.value, 1);
      expect(
        tester
            .widget<IgnorePointer>(
              find
                  .descendant(
                    of: _chip('👍'),
                    matching: find.byType(IgnorePointer),
                  )
                  .first,
            )
            .ignoring,
        isTrue,
      );

      await tester.pump(const Duration(milliseconds: 51));
      await tester.pump();
      expect(_chip('👍'), findsNothing);
      expect(_chip('❤️'), findsOneWidget);
    });

    testWidgets('the last one leaves no room behind', (tester) async {
      final timeline = await openRoom(tester, messages: [_first]);
      final bareHeight = tester.getSize(_row('first')).height;
      await deliver(tester, timeline, [
        _message('first', reactions: const [_thumbsUp]),
      ]);
      await tester.pumpAndSettle();
      expect(tester.getSize(_row('first')).height, greaterThan(bareHeight));

      await deliver(tester, timeline, [_first]);
      await tester.pumpAndSettle();

      expect(_chip('👍'), findsNothing);
      expect(tester.getSize(_row('first')).height, bareHeight);
    });

    testWidgets('changes its colour over a short step when the user joins '
        'it, and its count at once', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_heart]),
        ],
      );
      final colorScheme = Theme.of(tester.element(_chip('❤️'))).colorScheme;
      expect(_chipColor(tester, '❤️'), colorScheme.surfaceContainerHighest);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart]),
      ]);
      expect(
        find.descendant(of: _chip('❤️'), matching: find.text('3')),
        findsOneWidget,
      );
      expect(_chipScale(tester, '❤️').scale.value, 1);
      await tester.pump(const Duration(milliseconds: 75));
      expect(
        _chipColor(tester, '❤️'),
        isNot(
          anyOf(
            colorScheme.surfaceContainerHighest,
            colorScheme.primaryContainer,
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 76));
      expect(_chipColor(tester, '❤️'), colorScheme.primaryContainer);
    });

    testWidgets('comes and goes at once under reduced motion', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [_first],
        reducedMotion: true,
      );

      await deliver(tester, timeline, [
        _message('first', reactions: const [_thumbsUp, _heart]),
      ]);
      expect(_chipScale(tester, '👍').scale.value, 1);
      expect(_chipOpacity(tester, '👍'), 1);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart]),
      ]);
      expect(_chip('👍'), findsNothing);
      expect(
        _chipColor(tester, '❤️'),
        Theme.of(tester.element(_chip('❤️'))).colorScheme.primaryContainer,
      );
    });
  });

  testWidgets('a message that eases in is where it is painted for a pointer '
      'and for a screen reader', (tester) async {
    final semantics = tester.ensureSemantics();
    final timeline = await openRoom(tester, messages: [_first, _second]);
    final body = find.textContaining('Body of third');
    Rect readRect() {
      var node = tester.getSemantics(body);
      var rect = node.rect;
      for (; node.parent != null; node = node.parent!) {
        final transform = node.transform;
        if (transform != null) {
          rect = MatrixUtils.transformRect(transform, rect);
        }
      }
      return rect;
    }

    await deliver(tester, timeline, [_first, _second, _third]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    final rise = _riseLeft(tester, 'third');
    expect(rise, greaterThan(2));
    final painted = tester.getRect(body);
    final read = readRect();
    final belowItsPlace = painted.bottomCenter - const Offset(0, 1);
    final hit = tester.hitTestOnBinding(belowItsPlace);

    await tester.pumpAndSettle();
    final settled = tester.getRect(body);
    expect(painted, settled.shift(Offset(0, rise)));
    expect(settled.contains(belowItsPlace), isFalse);
    expect(
      hit.path.map((entry) => entry.target),
      contains(tester.renderObject(body)),
    );
    expect(read.top, moreOrLessEquals(readRect().top + rise, epsilon: 0.01));
    semantics.dispose();
  });

  group('a right-click opens the menu of a message', () {
    Future<void> rightClick(WidgetTester tester, String id) async {
      await tester.tap(
        find.textContaining('Body of $id').first,
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
    }

    testWidgets('that is easing in', (tester) async {
      final timeline = await openRoom(tester, messages: [_first, _second]);
      await deliver(tester, timeline, [_first, _second, _third]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(_entrance(tester, 'third')!.opacity.value, lessThan(1));

      await rightClick(tester, 'third');

      expect(find.text('Reply'), findsOneWidget);
    });

    testWidgets('above a preview that is closing', (tester) async {
      await openRoom(tester, messages: [_first, _second]);
      await replyTo(tester, 'first');
      await tester.pumpAndSettle();
      final open = _previewStripHeight(tester);
      await tester.tap(find.byTooltip('Cancel reply'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 75));
      expect(_previewStripHeight(tester), inExclusiveRange(0, open));

      await rightClick(tester, 'second');

      expect(find.text('Reply'), findsOneWidget);
    });
  });

  group('the preview of what the composer replies to', () {
    testWidgets('opens over a short step and closes a step sooner', (
      tester,
    ) async {
      await openRoom(tester, messages: [_first, _second]);
      expect(_previewStripHeight(tester), 0);

      await replyTo(tester, 'first');
      expect(_replyPreview('first'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 50));
      final opening = _previewStripHeight(tester);
      expect(opening, greaterThan(0));
      await tester.pump(const Duration(milliseconds: 151));
      final open = _previewStripHeight(tester);
      expect(open, greaterThan(opening));
      await tester.pump(const Duration(milliseconds: 100));
      expect(_previewStripHeight(tester), open);

      await tester.tap(find.byTooltip('Cancel reply'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 75));
      expect(_replyPreview('first'), findsOneWidget);
      expect(_previewStripHeight(tester), inExclusiveRange(0, open));
      await tester.pump(const Duration(milliseconds: 76));
      await tester.pump();
      expect(_replyPreview('first'), findsNothing);
      expect(_previewStripHeight(tester), 0);
    });

    testWidgets('fades over to another message without closing', (
      tester,
    ) async {
      await openRoom(tester, messages: [_first, _second]);
      await replyTo(tester, 'first');
      await tester.pumpAndSettle();
      final open = _previewStripHeight(tester);

      await replyTo(tester, 'second');
      await tester.pump(const Duration(milliseconds: 50));
      expect(_replyPreview('first'), findsOneWidget);
      expect(_replyPreview('second'), findsOneWidget);
      expect(_previewStripHeight(tester), open);

      await tester.pump(const Duration(milliseconds: 51));
      await tester.pump();
      expect(_replyPreview('first'), findsNothing);
      expect(_replyPreview('second'), findsOneWidget);
    });

    testWidgets('opens, changes and closes at once under reduced motion', (
      tester,
    ) async {
      await openRoom(tester, messages: [_first, _second], reducedMotion: true);

      await replyTo(tester, 'first');
      final open = _previewStripHeight(tester);
      expect(open, greaterThan(0));
      await tester.pumpAndSettle();
      expect(_previewStripHeight(tester), open);

      await replyTo(tester, 'second');
      await tester.pump();
      expect(_replyPreview('first'), findsNothing);
      expect(_replyPreview('second'), findsOneWidget);

      await tester.tap(find.byTooltip('Cancel reply'));
      await tester.pump();
      expect(_replyPreview('second'), findsNothing);
      expect(_previewStripHeight(tester), 0);
    });
  });
}
