import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/bubble/reaction_motion.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/motion_presence.dart';
import 'package:meteor/widgets/motion_reveal.dart';

import '../../support/animation_controller_watch.dart';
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
const _myThumbsUp = ChatMessageReaction(key: '👍', count: 1, isMe: true);
const _party = ChatMessageReaction(key: '🎉', count: 1);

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

/// The transforms a pulse puts on the emoji of the chip while it plays; at
/// rest there are none.
Finder _emojiPulse(String key) => find.descendant(
  of: find.descendant(
    of: _chip(key),
    matching: find.byType(ReactionPulseTransition),
  ),
  matching: find.byType(Transform),
);

double _emojiScale(WidgetTester tester, String key) =>
    tester.widget<Transform>(_emojiPulse(key).last).transform.entry(0, 0);

double _emojiLift(WidgetTester tester, String key) => tester
    .widget<Transform>(_emojiPulse(key).first)
    .transform
    .getTranslation()
    .y;

Finder _chipCount(String key, int count) =>
    find.descendant(of: _chip(key), matching: find.text('$count'));

Finder _chipCountAnywhere(String key, int count) => find.descendant(
  of: find.byKey(ValueKey<String>(key), skipOffstage: false),
  matching: find.text('$count', skipOffstage: false),
);

Finder _emojiPulseAnywhere(String key) => find.descendant(
  of: find.descendant(
    of: find.byKey(ValueKey<String>(key), skipOffstage: false),
    matching: find.byType(ReactionPulseTransition, skipOffstage: false),
  ),
  matching: find.byType(Transform, skipOffstage: false),
);

/// Whether the chip is mounted and inside the list, rather than only kept
/// beyond its edge.
bool _isChipOnScreen(WidgetTester tester, String key) {
  final chip = find.byKey(ValueKey<String>(key), skipOffstage: false);
  expect(chip, findsOneWidget);
  return tester
      .getRect(find.byType(MessageList))
      .overlaps(tester.getRect(chip));
}

/// Moves the newest messages just below the list, where it still keeps them.
Future<void> _scrollAway(WidgetTester tester) async {
  final gesture = await tester.startGesture(
    tester.getCenter(find.byType(MessageList)),
  );
  await gesture.moveBy(const Offset(0, 200));
  await gesture.moveBy(const Offset(0, 200));
  await tester.pump();
  await tester.pump();
  await gesture.up();
  await tester.pump();
}

Future<void> _scrollBack(WidgetTester tester) async {
  final gesture = await tester.startGesture(
    tester.getCenter(find.byType(MessageList)),
  );
  await gesture.moveBy(const Offset(0, -200));
  await gesture.moveBy(const Offset(0, -200));
  await tester.pump();
  await gesture.up();
  await tester.pump();
}

Finder _replyPreview(String id) => find.text('Replying to User $id');

/// The strip right above the input; the failures of attachments and of
/// sending open above it.
double _previewStripHeight(WidgetTester tester) => tester
    .getSize(
      find
          .byWidgetPredicate(
            (widget) =>
                widget is MotionReveal && widget.pace == RevealPace.strip,
          )
          .last,
    )
    .height;

ChatMessage _own(String id, {List<String> readBy = const []}) => ChatMessage(
  id: id,
  eventId: '\$$id',
  senderId: '@me:localhost',
  senderName: 'Me',
  body: 'Body of $id',
  isMe: true,
  readReceipts: [for (final user in readBy) ChatReadReceipt(userId: user)],
  timestamp: DateTime(2026, 1, 1, 10),
);

/// The receipt avatar of [userId] under the message [id].
Finder _receipt(String id, String userId) => find.descendant(
  of: _row(id),
  matching: find.byWidgetPredicate(
    (widget) => widget is Avatar && widget.radius == 8 && widget.name == userId,
  ),
);

/// The presence around [receipt]: the closest is that of its reader, the
/// outermost that of the receipts of the message as a whole.
MotionPresence _presence(
  WidgetTester tester,
  Finder receipt, {
  required bool ofAll,
}) {
  final presences = tester.widgetList<MotionPresence>(
    find.ancestor(of: receipt, matching: find.byType(MotionPresence)),
  );
  return ofAll ? presences.last : presences.first;
}

/// The [T] of the receipt transition around [receipt]: of its reader's own
/// presence, or with [ofAll] that of the receipts of the message as a whole.
List<T> _receiptParts<T extends Widget>(
  WidgetTester tester,
  Finder receipt, {
  required bool ofAll,
}) {
  final presence = _presence(tester, receipt, ofAll: ofAll);
  return tester
      .widgetList<T>(
        find.descendant(of: find.byWidget(presence), matching: find.byType(T)),
      )
      .toList();
}

double _receiptOpacity(
  WidgetTester tester,
  Finder receipt, {
  bool ofAll = true,
}) => _receiptParts<Opacity>(tester, receipt, ofAll: ofAll).first.opacity;

/// How large the receipt is drawn, relative to its size.
double _receiptScale(
  WidgetTester tester,
  Finder receipt, {
  bool ofAll = true,
}) => _receiptParts<Transform>(
  tester,
  receipt,
  ofAll: ofAll,
)[1].transform.storage[0];

/// How far down from its place the receipt is drawn.
double _receiptShift(
  WidgetTester tester,
  Finder receipt, {
  bool ofAll = true,
}) => _receiptParts<Transform>(
  tester,
  receipt,
  ofAll: ofAll,
).first.transform.getTranslation().y;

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
        _message('first', reactions: const [_thumbsUp, _party]),
      ]);
      await deliver(tester, timeline, [
        _message('first', reactions: const [_party]),
      ]);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_chip('👍'), findsOneWidget);
      expect(_chipScale(tester, '🎉').scale.value, lessThan(1));

      isMotionReduced.value = true;
      await tester.pump();
      expect(_chip('👍'), findsNothing);
      expect(_chipScale(tester, '🎉').scale.value, 1);
      expect(_chipOpacity(tester, '🎉'), 1);

      isMotionReduced.value = false;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(_chip('👍'), findsNothing);
      expect(_chipScale(tester, '🎉').scale.value, 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('the message comes with is simply there', (tester) async {
      final timeline = await openRoom(tester, messages: [_first]);

      await deliver(tester, timeline, [
        _first,
        _message('second', reactions: const [_thumbsUp, _myHeart]),
      ]);
      await tester.pump(const Duration(milliseconds: 30));

      expect(_chipScale(tester, '👍').scale.value, 1);
      expect(_chipOpacity(tester, '👍'), 1);
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 3), findsOneWidget);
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
        _message('first', reactions: const [_thumbsUp, _party]),
      ]);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_chipScale(tester, '🎉').scale.value, inExclusiveRange(0.8, 1));

      await tester.pump(const Duration(milliseconds: 151));
      await tester.pump();
      expect(_chipScale(tester, '👍').scale.value, 1);
      expect(_chipScale(tester, '🎉').scale.value, 1);
      expect(_chipOpacity(tester, '🎉'), 1);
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
        'it', (tester) async {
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

    testWidgets('hops its emoji and rolls its count up when the user joins '
        'it', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_heart]),
        ],
      );
      expect(_emojiPulse('❤️'), findsNothing);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart]),
      ]);
      await tester.pump(const Duration(milliseconds: 120));
      expect(_emojiScale(tester, '❤️'), greaterThan(1.2));
      expect(_emojiLift(tester, '❤️'), lessThan(-3));
      expect(_chipCount('❤️', 2), findsOneWidget);
      expect(_chipCount('❤️', 3), findsOneWidget);
      expect(
        tester.getTopLeft(_chipCount('❤️', 3)).dy,
        greaterThan(tester.getTopLeft(_chipCount('❤️', 2)).dy),
      );

      await tester.pump(const Duration(milliseconds: 281));
      await tester.pump();
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 2), findsNothing);
      expect(_chipCount('❤️', 3), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('hops its emoji as it grows into place when the user is '
        'the first', (tester) async {
      final timeline = await openRoom(tester, messages: [_first]);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_myThumbsUp]),
      ]);
      await tester.pump(const Duration(milliseconds: 120));
      expect(_emojiScale(tester, '👍'), greaterThan(1.2));

      await tester.pump(const Duration(milliseconds: 281));
      await tester.pump();
      expect(_emojiPulse('👍'), findsNothing);
      expect(_chipScale(tester, '👍').scale.value, 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('dips its emoji and rolls its count down when the user '
        'takes it back', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_myHeart]),
        ],
      );

      await deliver(tester, timeline, [
        _message('first', reactions: const [_heart]),
      ]);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_emojiScale(tester, '❤️'), lessThan(0.9));
      expect(_emojiLift(tester, '❤️'), 0);
      expect(
        tester.getTopLeft(_chipCount('❤️', 2)).dy,
        lessThan(tester.getTopLeft(_chipCount('❤️', 3)).dy),
      );

      await tester.pump(const Duration(milliseconds: 191));
      await tester.pump();
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 3), findsNothing);
      expect(_chipCount('❤️', 2), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('of somebody else rolls the count and leaves the emoji '
        'still', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_myHeart]),
        ],
      );

      await deliver(tester, timeline, [
        _message(
          'first',
          reactions: const [
            ChatMessageReaction(key: '❤️', count: 4, isMe: true),
          ],
        ),
      ]);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 3), findsOneWidget);
      expect(_chipCount('❤️', 4), findsOneWidget);
    });

    testWidgets('is simply there, like all that changed, when several '
        'change at once', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_thumbsUp, _heart]),
        ],
      );
      final colorScheme = Theme.of(tester.element(_chip('❤️'))).colorScheme;

      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart, _party]),
      ]);
      expect(_chip('👍'), findsNothing);
      expect(_chipScale(tester, '🎉').scale.value, 1);
      expect(_chipOpacity(tester, '🎉'), 1);
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 2), findsNothing);
      expect(_chipCount('❤️', 3), findsOneWidget);
      expect(_chipColor(tester, '❤️'), colorScheme.primaryContainer);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_emojiPulse('❤️'), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('is simply there when several people react with it at '
        'once', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_heart]),
        ],
      );

      await deliver(tester, timeline, [
        _message(
          'first',
          reactions: const [ChatMessageReaction(key: '❤️', count: 5)],
        ),
      ]);
      expect(_chipCount('❤️', 2), findsNothing);
      expect(_chipCount('❤️', 5), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 30));
      expect(tester.binding.hasScheduledFrame, isFalse);

      await deliver(tester, timeline, [
        _message(
          'first',
          reactions: const [ChatMessageReaction(key: '❤️', count: 6)],
        ),
      ]);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_chipCount('❤️', 5), findsOneWidget);
      expect(_chipCount('❤️', 6), findsOneWidget);
    });

    testWidgets('of the user changes at once under reduced motion', (
      tester,
    ) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_heart]),
        ],
        reducedMotion: true,
      );

      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart]),
      ]);
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 2), findsNothing);
      expect(_chipCount('❤️', 3), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_emojiPulse('❤️'), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_heart]),
      ]);
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 3), findsNothing);
      expect(_chipCount('❤️', 2), findsOneWidget);
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('stops hopping at once when motion is reduced meanwhile', (
      tester,
    ) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_heart]),
        ],
      );
      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart]),
      ]);
      await tester.pump(const Duration(milliseconds: 120));
      expect(_emojiPulse('❤️'), findsWidgets);

      isMotionReduced.value = true;
      await tester.pump();
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 2), findsNothing);
      // The colour is on its way since before and takes its step.
      await tester.pump(const Duration(milliseconds: 31));
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('widens its chip over the roll when a count first shows', (
      tester,
    ) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_party]),
        ],
      );
      final single = tester.getSize(_chip('🎉')).width;

      await deliver(tester, timeline, [
        _message(
          'first',
          reactions: const [ChatMessageReaction(key: '🎉', count: 2)],
        ),
      ]);
      await tester.pump(const Duration(milliseconds: 80));
      final rolling = tester.getSize(_chip('🎉')).width;
      await tester.pump(const Duration(milliseconds: 300));
      final counted = tester.getSize(_chip('🎉')).width;

      expect(rolling, greaterThan(single));
      expect(rolling, lessThan(counted));
    });

    testWidgets('stops all it plays when several change at once meanwhile', (
      tester,
    ) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_heart, _thumbsUp]),
        ],
      );
      final colorScheme = Theme.of(tester.element(_chip('❤️'))).colorScheme;
      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart, _thumbsUp]),
      ]);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_emojiPulse('❤️'), findsWidgets);
      expect(_chipCount('❤️', 2), findsOneWidget);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart, _party]),
      ]);

      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 2), findsNothing);
      expect(_chipCount('❤️', 3), findsOneWidget);
      expect(_chipColor(tester, '❤️'), colorScheme.primaryContainer);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_emojiPulse('❤️'), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('is simply there when it changes out of view', (tester) async {
      final history = _history(40);
      final timeline = await openRoom(
        tester,
        messages: [
          ...history,
          _message('first', reactions: const [_heart]),
        ],
      );
      await _scrollAway(tester);
      expect(_isChipOnScreen(tester, '❤️'), isFalse);

      await deliver(tester, timeline, [
        ...history,
        _message('first', reactions: const [_myHeart]),
      ]);

      expect(_chipCountAnywhere('❤️', 2), findsNothing);
      expect(_chipCountAnywhere('❤️', 3), findsOneWidget);
      expect(_emojiPulseAnywhere('❤️'), findsNothing);
      expect(tester.binding.transientCallbackCount, 0);
      await _scrollBack(tester);
      expect(_isChipOnScreen(tester, '❤️'), isTrue);
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 2), findsNothing);
    });

    testWidgets('ends what it plays at once when it is scrolled out of view, '
        'and does not play it again on the way back', (tester) async {
      final history = _history(40);
      final timeline = await openRoom(
        tester,
        messages: [
          ...history,
          _message('first', reactions: const [_heart]),
        ],
      );
      final colorScheme = Theme.of(tester.element(_chip('❤️'))).colorScheme;
      await deliver(tester, timeline, [
        ...history,
        _message('first', reactions: const [_myHeart]),
      ]);
      await tester.pump(const Duration(milliseconds: 40));
      expect(_emojiPulse('❤️'), findsWidgets);
      expect(_chipCount('❤️', 2), findsOneWidget);

      await _scrollAway(tester);
      expect(_isChipOnScreen(tester, '❤️'), isFalse);
      expect(_emojiPulseAnywhere('❤️'), findsNothing);
      expect(_chipCountAnywhere('❤️', 2), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);

      await _scrollBack(tester);
      expect(_isChipOnScreen(tester, '❤️'), isTrue);
      expect(_emojiPulse('❤️'), findsNothing);
      expect(_chipCount('❤️', 2), findsNothing);
      expect(_chipCount('❤️', 3), findsOneWidget);
      expect(_chipColor(tester, '❤️'), colorScheme.primaryContainer);
    });

    testWidgets('grows into place at once when it is scrolled out of view '
        'on its way', (tester) async {
      final history = _history(40);
      final timeline = await openRoom(
        tester,
        messages: [
          ...history,
          _message('first', reactions: const [_heart]),
        ],
      );
      await deliver(tester, timeline, [
        ...history,
        _message('first', reactions: const [_heart, _party]),
      ]);
      await tester.pump(const Duration(milliseconds: 30));
      expect(_chipOpacity(tester, '🎉'), lessThan(1));

      await _scrollAway(tester);
      expect(_isChipOnScreen(tester, '🎉'), isFalse);
      expect(tester.binding.transientCallbackCount, 0);

      await _scrollBack(tester);
      expect(_chipOpacity(tester, '🎉'), 1);
      expect(_chipScale(tester, '🎉').scale.value, 1);
    });

    testWidgets('lets go of what played as soon as it is done, and plays '
        'again', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_heart]),
        ],
      );
      final controllers = AnimationControllerWatch();
      addTearDown(controllers.dispose);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart]),
      ]);
      await tester.pump(const Duration(milliseconds: 60));
      expect(controllers.created, isNotEmpty);
      await tester.pump(const Duration(milliseconds: 500));
      expect(controllers.undisposed, isEmpty);

      await deliver(tester, timeline, [
        _message('first', reactions: const [_heart]),
      ]);
      await tester.pump(const Duration(milliseconds: 80));
      expect(_emojiScale(tester, '❤️'), lessThan(0.9));
      await tester.pump(const Duration(milliseconds: 500));
      expect(controllers.undisposed, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('dips its emoji as it leaves when the user takes back the '
        'last one', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_myThumbsUp]),
        ],
      );

      await deliver(tester, timeline, [_message('first')]);
      await tester.pump(const Duration(milliseconds: 80));
      expect(_emojiScale(tester, '👍'), lessThan(0.9));
      expect(_emojiLift(tester, '👍'), 0);
      expect(_chipOpacity(tester, '👍'), greaterThan(0));
      await tester.pump(const Duration(milliseconds: 70));
      expect(_chip('👍'), findsOneWidget);
      expect(_emojiScale(tester, '👍'), lessThan(1));

      await tester.pump(const Duration(milliseconds: 130));
      await tester.pump();
      expect(_chip('👍'), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('dips instead of hopping on when the user takes it back '
        'right away', (tester) async {
      final timeline = await openRoom(tester, messages: [_message('first')]);
      await deliver(tester, timeline, [
        _message('first', reactions: const [_myThumbsUp]),
      ]);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_emojiLift(tester, '👍'), lessThan(0));

      await deliver(tester, timeline, [_message('first')]);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_emojiLift(tester, '👍'), 0);
      expect(_emojiScale(tester, '👍'), lessThan(0.9));
    });

    testWidgets('leaves at once when the user takes back the last one under '
        'reduced motion', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_myThumbsUp]),
        ],
        reducedMotion: true,
      );

      await deliver(tester, timeline, [_message('first')]);

      expect(_chip('👍'), findsNothing);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('lets go of its tickers when the room closes while it '
        'plays', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _message('first', reactions: const [_heart, _party]),
        ],
      );
      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart, _party]),
      ]);
      await deliver(tester, timeline, [
        _message('first', reactions: const [_myHeart]),
      ]);
      await tester.pump(const Duration(milliseconds: 60));
      expect(_emojiPulse('❤️'), findsWidgets);
      expect(_chipCount('❤️', 2), findsOneWidget);
      expect(_chip('🎉'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
      expect(tester.binding.transientCallbackCount, 0);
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

  group('a read receipt', () {
    Map<String, Object?> member(String userId) => {
      'userId': userId,
      'displayName': userId,
      'avatarUrl': null,
      'membership': 'joined',
      'role': 'user',
      'isCurrentUser': false,
      'powerLevel': 0,
      'canKick': false,
      'canBan': false,
      'canUnban': false,
      'canChangePowerLevel': false,
      'verification': 'unknown',
    };

    setUp(() {
      MeteorNative.instanceForTesting = FakeNative(
        responses: {
          ...chatRoomResponses,
          'room_members': {
            'members': [member('@ann:localhost'), member('@bob:localhost')],
            'canChangePowerLevels': false,
            'maxGrantablePowerLevel': 0,
            'defaultPowerLevel': 0,
            'canNotifyRoom': false,
          },
        },
      );
    });

    testWidgets('is simply there when the room opens', (tester) async {
      await openRoom(
        tester,
        messages: [
          _own('one', readBy: ['@ann:localhost']),
        ],
      );
      final receipt = _receipt('one', '@ann:localhost');

      expect(receipt, findsOneWidget);
      expect(_receiptOpacity(tester, receipt), 1);
      expect(_receiptOpacity(tester, receipt, ofAll: false), 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('leaves where the reader was and comes in where they read up '
        'to, each in its row', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _own('one', readBy: ['@ann:localhost']),
          _own('two'),
        ],
      );
      final watch = AnimationControllerWatch();
      addTearDown(watch.dispose);

      await deliver(tester, timeline, [
        _own('one'),
        _own('two', readBy: ['@ann:localhost']),
      ]);
      final leaving = _receipt('one', '@ann:localhost');
      final coming = _receipt('two', '@ann:localhost');
      expect(leaving, findsOneWidget);
      expect(_receiptOpacity(tester, coming), 0);
      expect(_receiptScale(tester, coming), closeTo(0.3, 0.001));
      expect(_receiptShift(tester, coming), closeTo(-10, 0.001));
      expect(_receiptOpacity(tester, leaving), 1);

      await tester.pump(const Duration(milliseconds: 60));
      // Both move while they can be seen: the one that comes drops into
      // place from above, the one that leaves sinks on towards the next.
      expect(_receiptOpacity(tester, leaving), 1);
      expect(_receiptScale(tester, leaving), inExclusiveRange(0.3, 0.9));
      expect(_receiptShift(tester, leaving), inExclusiveRange(1, 10));
      expect(_receiptOpacity(tester, coming), greaterThan(0.5));
      expect(_receiptScale(tester, coming), inExclusiveRange(0.3, 1));
      expect(_receiptShift(tester, coming), inExclusiveRange(-10, 0));
      // Not one flying from the one row to the other.
      expect(
        tester.getCenter(coming).dy,
        greaterThan(tester.getCenter(leaving).dy),
      );

      await tester.pump(const Duration(milliseconds: 150));
      expect(_receiptOpacity(tester, leaving), inExclusiveRange(0, 1));
      await tester.pump(const Duration(milliseconds: 41));
      await tester.pump();
      expect(leaving, findsNothing);
      expect(_receiptScale(tester, coming), lessThan(1));

      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 1));
      expect(_receiptOpacity(tester, coming), 1);
      expect(_receiptScale(tester, coming), 1);
      expect(_receiptShift(tester, coming), 0);
      expect(watch.created, isNotEmpty);
      expect(watch.undisposed, isEmpty);
    });

    testWidgets('of a reader joining others comes in while the others slide '
        'aside', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _own('one', readBy: ['@ann:localhost']),
          _own('two', readBy: ['@bob:localhost']),
        ],
      );
      final bob = _receipt('two', '@bob:localhost');
      // Where it is in the row of avatars, which grows from its end.
      double bobStart() =>
          tester.getTopLeft(bob).dx -
          tester
              .getTopLeft(
                find.ancestor(of: bob, matching: find.byType(Stack)).first,
              )
              .dx;
      final bobBefore = bobStart();

      await deliver(tester, timeline, [
        _own('one'),
        _own('two', readBy: ['@ann:localhost', '@bob:localhost']),
      ]);
      final ann = _receipt('two', '@ann:localhost');
      expect(_receiptOpacity(tester, bob), 1);
      expect(_receiptOpacity(tester, ann, ofAll: false), 0);

      await tester.pump(const Duration(milliseconds: 30));
      expect(
        _receiptOpacity(tester, ann, ofAll: false),
        inExclusiveRange(0, 1),
      );
      expect(
        _receiptScale(tester, ann, ofAll: false),
        inExclusiveRange(0.3, 1),
      );
      final bobHalfway = bobStart();
      expect(bobHalfway, isNot(bobBefore));

      await tester.pump(const Duration(milliseconds: 270));
      await tester.pump(const Duration(milliseconds: 1));
      expect(_receiptOpacity(tester, ann, ofAll: false), 1);
      final bobAfter = bobStart();
      expect(bobHalfway, inExclusiveRange(bobBefore, bobAfter));
    });

    testWidgets('of one of several readers who reads on shrinks and fades out '
        'where it was, out of reach', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _own('one', readBy: ['@ann:localhost', '@bob:localhost']),
          _own('two'),
        ],
      );
      final watch = AnimationControllerWatch();
      addTearDown(watch.dispose);
      final leaving = _receipt('one', '@ann:localhost');
      // Where it is in the row of avatars, which moves as the row shrinks.
      Offset place() =>
          tester.getCenter(leaving) -
          tester.getTopLeft(
            find
                .ancestor(
                  of: find
                      .ancestor(
                        of: leaving,
                        matching: find.byType(PositionedDirectional),
                      )
                      .first,
                  matching: find.byType(Stack),
                )
                .first,
          );
      final placeBefore = place();
      double nearestOpacity() => tester
          .widget<Opacity>(
            find.ancestor(of: leaving, matching: find.byType(Opacity)).first,
          )
          .opacity;

      await deliver(tester, timeline, [
        _own('one', readBy: ['@bob:localhost']),
        _own('two', readBy: ['@ann:localhost']),
      ]);
      expect(leaving, findsOneWidget);
      expect(nearestOpacity(), 1);
      expect(_receiptOpacity(tester, _receipt('one', '@bob:localhost')), 1);

      await tester.pump(const Duration(milliseconds: 60));
      // It sinks on where it was, while it can still be seen.
      expect(nearestOpacity(), 1);
      expect(place().dx, placeBefore.dx);
      expect(place().dy, greaterThan(placeBefore.dy + 1));
      expect(
        tester
            .widget<IgnorePointer>(
              find
                  .ancestor(of: leaving, matching: find.byType(IgnorePointer))
                  .first,
            )
            .ignoring,
        isTrue,
      );

      await tester.pump(const Duration(milliseconds: 150));
      expect(nearestOpacity(), inExclusiveRange(0, 1));
      await tester.pump(const Duration(milliseconds: 41));
      await tester.pump();
      expect(leaving, findsNothing);
      await tester.pump(const Duration(milliseconds: 300));
      expect(watch.created, isNotEmpty);
      expect(watch.undisposed, isEmpty);
    });

    testWidgets('of one of several readers leaves at once under reduced '
        'motion', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _own('one', readBy: ['@ann:localhost', '@bob:localhost']),
          _own('two'),
        ],
        reducedMotion: true,
      );

      await deliver(tester, timeline, [
        _own('one', readBy: ['@bob:localhost']),
        _own('two', readBy: ['@ann:localhost']),
      ]);

      expect(_receipt('one', '@ann:localhost'), findsNothing);
      expect(_receipt('one', '@bob:localhost'), findsOneWidget);
    });

    testWidgets('moves at once under reduced motion', (tester) async {
      final timeline = await openRoom(
        tester,
        messages: [
          _own('one', readBy: ['@ann:localhost']),
          _own('two'),
        ],
        reducedMotion: true,
      );

      await deliver(tester, timeline, [
        _own('one'),
        _own('two', readBy: ['@ann:localhost']),
      ]);

      expect(_receipt('one', '@ann:localhost'), findsNothing);
      final coming = _receipt('two', '@ann:localhost');
      expect(_receiptOpacity(tester, coming), 1);
      expect(_receiptScale(tester, coming), 1);
    });
  });
}
