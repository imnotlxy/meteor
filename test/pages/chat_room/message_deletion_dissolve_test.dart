import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/timeline_lifecycle.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_timeline.dart';

const _roomId = '!dissolve:localhost';
const _dissolveDuration = Duration(milliseconds: 800);
const _frame = Duration(milliseconds: 16);
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final List<String> deletedEventIds = [];

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'delete_message') {
      deletedEventIds.add(args['eventId']! as String);
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'knock_requests' => jsonEncode({
          'roomId': args['roomId'],
          'requests': <Object>[],
        }),
        'own_membership' => jsonEncode({
          'roomId': args['roomId'],
          'membership': 'joined',
        }),
        'pinned_messages' => jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'room_identity_warnings' => jsonEncode({
          'roomId': args['roomId'],
          'warnings': <Object>[],
        }),
        'typing_users' => jsonEncode({
          'roomId': args['roomId'],
          'users': <Object>[],
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

ChatMessage _message(
  String id,
  String body, {
  bool isMe = false,
  String? sender,
  DateTime? timestamp,
}) {
  final senderName = sender ?? id;
  return ChatMessage(
    id: id,
    eventId: '\$$id',
    senderId: isMe ? '@me:localhost' : '@$senderName:localhost',
    senderName: isMe ? 'Me' : 'User $senderName',
    body: body,
    isMe: isMe,
    canDelete: isMe,
    timestamp: timestamp ?? DateTime(2026, 1, 1, 10),
  );
}

ChatMessage _deleted(ChatMessage message) => ChatMessage(
  id: message.id,
  eventId: message.eventId,
  isSystem: true,
  senderId: message.senderId,
  senderName: message.senderName,
  body: '',
  isMe: message.isMe,
  redaction: const ChatRedaction(
    redactedById: '@me:localhost',
    redactedByName: 'Me',
    isRedactedByMe: true,
  ),
  timestamp: message.timestamp,
);

final _above = _message('above', 'Above the deleted one');
final _target = _message('target', 'First to go', isMe: true);
final _other = _message('other', 'Second to go', isMe: true);
final _below = _message('below', 'Below the deleted one');

Finder _dissolving(String id) => find.byKey(ValueKey('dissolving-$id'));

void main() {
  late Directory dataDir;
  late _FakeNative native;
  late List<Object?> haptics;

  int mediumImpacts() =>
      haptics.where((type) => type == 'HapticFeedbackType.mediumImpact').length;

  setUp(() async {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    dataDir = await Directory.systemTemp.createTemp('meteor_dissolve_test');
    addTearDown(() => dataDir.delete(recursive: true));
    haptics = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            haptics.add(call.arguments);
          }
          return null;
        });
    // Waiting for real rasterization lets the composer's recorder reach its
    // plugin, which tests do not have.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, (call) async => null);
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(SystemChannels.platform, null)
      ..setMockMethodCallHandler(_recorderChannel, null);
    MeteorNative.instanceForTesting = null;
  });

  Future<FakeTimeline> openRoom(
    WidgetTester tester, {
    List<ChatMessage>? messages,
    bool showDeletedMessages = true,
    bool animate = true,
    bool unrasterizable = false,
  }) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Created outside the fake async zone, whose microtasks would hold up
    // the writes.
    final settings = (await tester.runAsync(() async {
      final settings = AppSettingsController(dataDir: dataDir.path);
      await settings.setShowDeletedMessages(showDeletedMessages);
      await settings.setAnimateMessageDeletion(animate);
      return settings;
    }))!;
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(
      messages: messages ?? [_above, _target, _below],
    );
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Builder(
            builder: (context) => MediaQuery(
              // Pictures this dense cannot be rasterized, which only shows
              // once they are drawn.
              data: MediaQuery.of(context)
                  .copyWith(devicePixelRatio: unrasterizable ? 20000 : null),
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

  Future<void> deleteFromMenu(WidgetTester tester, String body) async {
    await tester.longPress(find.textContaining(body));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
  }

  /// Hands the page a new snapshot and pumps until it is shown.
  Future<void> deliver(
    WidgetTester tester,
    FakeTimeline timeline,
    List<ChatMessage> messages,
  ) async {
    timeline.replaceMessages(messages);
    await tester.pump();
    await tester.pump();
  }

  /// Lets the pictures of crumbling rows finish rasterizing, which the buzz
  /// waits for, by waiting for one more picture queued after them.
  Future<void> settleRasterization(WidgetTester tester) async {
    await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawPaint(Paint());
      final picture = recorder.endRecording();
      final image = picture.toImageSync(1, 1);
      await image.toByteData();
      image.dispose();
      picture.dispose();
    });
    await tester.pump();
  }

  double rowHeight(WidgetTester tester, String id) =>
      tester.getSize(find.byKey(ValueKey('selectable-$id'))).height;

  double dissolvingHeight(WidgetTester tester, String id) =>
      tester.getSize(_dissolving(id)).height;

  testWidgets('a message deleted on screen crumbles away and resizes to its '
      'deletion note', (tester) async {
    final timeline = await openRoom(tester);
    final startHeight = rowHeight(tester, 'target');

    await deliver(tester, timeline, [_above, _deleted(_target), _below]);

    expect(_dissolving('target'), findsOneWidget);
    expect(dissolvingHeight(tester, 'target'), startHeight);

    await tester.pump(_dissolveDuration ~/ 2);
    final noteHeight = tester
        .getSize(
          find.descendant(
            of: _dissolving('target'),
            matching: find.byType(FadeTransition),
          ),
        )
        .height;
    expect(noteHeight, isNot(startHeight));
    final midHeight = dissolvingHeight(tester, 'target');
    expect(midHeight, inExclusiveRange(noteHeight, startHeight));

    await tester.pump(_dissolveDuration ~/ 2);
    expect(dissolvingHeight(tester, 'target'), noteHeight);
    final aboveAtEnd = tester.getTopLeft(
      find.textContaining('Above the deleted one'),
    );

    await tester.pump(_frame);
    expect(_dissolving('target'), findsNothing);
    expect(find.textContaining('You deleted a message'), findsOneWidget);
    expect(
      tester.getTopLeft(find.textContaining('Above the deleted one')),
      aboveAtEnd,
      reason: 'the note takes over from the animation without a jump',
    );
    expect(tester.binding.transientCallbackCount, 0);
    expect(mediumImpacts(), 0, reason: 'nobody deleted it from this page');
  });

  testWidgets('with deleted messages hidden, the row shrinks to nothing and '
      'then leaves the list', (tester) async {
    final timeline = await openRoom(tester, showDeletedMessages: false);
    final startHeight = rowHeight(tester, 'target');

    await deliver(tester, timeline, [_above, _deleted(_target), _below]);
    expect(dissolvingHeight(tester, 'target'), startHeight);

    await tester.pump(_dissolveDuration);
    expect(dissolvingHeight(tester, 'target'), 0);
    final aboveAtEnd = tester.getTopLeft(
      find.textContaining('Above the deleted one'),
    );

    await tester.pump(_frame);
    expect(_dissolving('target'), findsNothing);
    expect(find.textContaining('You deleted a message'), findsNothing);
    expect(
      tester.getTopLeft(find.textContaining('Above the deleted one')),
      aboveAtEnd,
    );
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('deleting a message buzzes once as it starts to crumble', (
    tester,
  ) async {
    final timeline = await openRoom(tester);

    await deleteFromMenu(tester, 'First to go');
    expect(native.deletedEventIds, [r'$target']);
    haptics.clear();

    await deliver(tester, timeline, [_above, _deleted(_target), _below]);
    expect(_dissolving('target'), findsOneWidget);
    await settleRasterization(tester);
    expect(mediumImpacts(), 1);

    await tester.pump(_dissolveDuration);
    await tester.pump(_frame);
    expect(mediumImpacts(), 1);
  });

  testWidgets('deleting several messages at once buzzes once', (tester) async {
    final timeline = await openRoom(
      tester,
      messages: [_above, _target, _other, _below],
    );

    await tester.longPress(find.textContaining('First to go'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Second to go'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(native.deletedEventIds, unorderedEquals([r'$target', r'$other']));
    haptics.clear();

    await deliver(tester, timeline, [
      _above,
      _deleted(_target),
      _other,
      _below,
    ]);
    final otherDeleted = _deleted(_other);
    await deliver(tester, timeline, [
      _above,
      timeline.messages[1],
      otherDeleted,
      _below,
    ]);

    expect(_dissolving('target'), findsOneWidget);
    expect(_dissolving('other'), findsOneWidget);
    await settleRasterization(tester);
    expect(mediumImpacts(), 1);

    await tester.pump(_dissolveDuration);
    await tester.pump(_frame);
    expect(mediumImpacts(), 1);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('with the setting off, a deleted message is replaced at once '
      'without a buzz', (tester) async {
    final timeline = await openRoom(tester, animate: false);
    await deleteFromMenu(tester, 'First to go');
    haptics.clear();
    await deliver(tester, timeline, [_above, _deleted(_target), _below]);

    expect(_dissolving('target'), findsNothing);
    expect(find.textContaining('You deleted a message'), findsOneWidget);
    expect(mediumImpacts(), 0);
  });

  testWidgets('with reduced motion, a deleted message is replaced at once '
      'without a buzz', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final timeline = await openRoom(tester);

    await deleteFromMenu(tester, 'First to go');
    haptics.clear();
    await deliver(tester, timeline, [_above, _deleted(_target), _below]);

    expect(_dissolving('target'), findsNothing);
    expect(find.textContaining('You deleted a message'), findsOneWidget);
    expect(mediumImpacts(), 0);
  });

  testWidgets('messages that were deleted before they were loaded do not '
      'crumble', (tester) async {
    final older = _message('older', 'Older');
    final timeline = await openRoom(tester, messages: [_deleted(_target)]);
    expect(_dissolving('target'), findsNothing);

    await deliver(tester, timeline, [
      _deleted(older),
      timeline.messages.single,
    ]);

    expect(_dissolving('older'), findsNothing);
    expect(_dissolving('target'), findsNothing);
  });

  testWidgets('messages a replaced timeline shows deleted do not crumble', (
    tester,
  ) async {
    final timeline = await openRoom(tester);

    timeline.emitLifecycle(const TimelineReplaced('key'));
    await tester.pump();
    await deliver(tester, timeline, [
      _message('above', 'Above the deleted one'),
      _deleted(_target),
      _message('below', 'Below the deleted one'),
    ]);

    expect(_dissolving('target'), findsNothing);
    expect(find.textContaining('You deleted a message'), findsOneWidget);
  });

  testWidgets('a picture that fails to rasterize after it was handed out '
      'leaves only the resizing, without a buzz', (tester) async {
    final timeline = await openRoom(tester, unrasterizable: true);
    final startHeight = rowHeight(tester, 'target');

    await deleteFromMenu(tester, 'First to go');
    haptics.clear();
    await deliver(tester, timeline, [_above, _deleted(_target), _below]);
    expect(_dissolving('target'), findsOneWidget);
    expect(dissolvingHeight(tester, 'target'), startHeight);

    await settleRasterization(tester);
    await tester.pump(_dissolveDuration ~/ 2);
    expect(tester.takeException(), isNull);
    expect(
      dissolvingHeight(tester, 'target'),
      lessThan(startHeight),
      reason: 'the row resizes all the same',
    );

    await tester.pump(_dissolveDuration ~/ 2);
    await tester.pump(_frame);
    expect(tester.takeException(), isNull);
    expect(_dissolving('target'), findsNothing);
    expect(find.textContaining('You deleted a message'), findsOneWidget);
    expect(mediumImpacts(), 0, reason: 'no particles showed');
  });

  group('rows around a message shrinking away stay in place', () {
    double topOf(WidgetTester tester, String text) =>
        tester.getTopLeft(find.textContaining(text)).dy;

    // The list only places rows to within half a pixel each.
    Matcher near(double top) => closeTo(top, 1);

    /// Plays the deletion of [deleted] from [before] to [after] and checks
    /// that [anchorText], above it, moves without a jump at the start and at
    /// the end, where the row leaves the list.
    Future<void> expectSmoothRemoval(
      WidgetTester tester, {
      required List<ChatMessage> before,
      required List<ChatMessage> after,
      required String deletedId,
      required String anchorText,
    }) async {
      final timeline = await openRoom(
        tester,
        messages: before,
        showDeletedMessages: false,
      );
      final anchorBefore = topOf(tester, anchorText);

      await deliver(tester, timeline, after);
      expect(_dissolving(deletedId), findsOneWidget);
      expect(topOf(tester, anchorText), near(anchorBefore));

      await tester.pump(_dissolveDuration ~/ 2);
      final anchorMidway = topOf(tester, anchorText);
      await tester.pump(_dissolveDuration ~/ 2);
      final anchorAtEnd = topOf(tester, anchorText);
      expect(
        anchorMidway,
        inInclusiveRange(
          math.min(anchorBefore, anchorAtEnd) - 1,
          math.max(anchorBefore, anchorAtEnd) + 1,
        ),
      );

      await tester.pump(_frame);
      expect(_dissolving(deletedId), findsNothing);
      expect(topOf(tester, anchorText), near(anchorAtEnd));
      expect(tester.binding.transientCallbackCount, 0);
    }

    testWidgets('when the next message by the same sender now starts the '
        'group', (tester) async {
      final first = _message('first', 'First by Y', sender: 'y');
      final second = _message('second', 'Second by Y', sender: 'y');
      await expectSmoothRemoval(
        tester,
        before: [_above, first, second],
        after: [_above, _deleted(first), second],
        deletedId: 'first',
        anchorText: 'Above the deleted one',
      );

      expect(find.text('User y'), findsOneWidget);
    });

    testWidgets('when the messages before and after it now group together', (
      tester,
    ) async {
      final earlier = _message('earlier', 'Earlier by Y', sender: 'y');
      final later = _message('later', 'Later by Y', sender: 'y');

      await expectSmoothRemoval(
        tester,
        before: [_above, earlier, _target, later],
        after: [_above, earlier, _deleted(_target), later],
        deletedId: 'target',
        anchorText: 'Above the deleted one',
      );

      expect(find.text('User y'), findsOneWidget);
    });

    testWidgets('when it was the only message of its day', (tester) async {
      final lone = _message(
        'lone',
        'Alone on its day',
        timestamp: DateTime(2026, 1, 2, 10),
      );
      final nextDay = _message(
        'next',
        'On the day after',
        timestamp: DateTime(2026, 1, 3, 10),
      );

      await expectSmoothRemoval(
        tester,
        before: [_above, lone, nextDay],
        after: [_above, _deleted(lone), nextDay],
        deletedId: 'lone',
        anchorText: 'Above the deleted one',
      );

      final l10n = tester.element(find.byType(ChatRoomPage)).l10n;
      expect(
        find.text(
          formatDaySeparatorLabel(lone.timestamp, DateTime.now(), l10n),
        ),
        findsNothing,
      );
    });

    testWidgets('when its day separator moves on to the next message', (
      tester,
    ) async {
      final first = _message(
        'first',
        'First of its day',
        timestamp: DateTime(2026, 1, 2, 10),
      );
      final second = _message(
        'second',
        'Second of its day',
        timestamp: DateTime(2026, 1, 2, 11),
      );

      await expectSmoothRemoval(
        tester,
        before: [_above, first, second],
        after: [_above, _deleted(first), second],
        deletedId: 'first',
        anchorText: 'Above the deleted one',
      );

      final l10n = tester.element(find.byType(ChatRoomPage)).l10n;
      expect(
        find.text(
          formatDaySeparatorLabel(first.timestamp, DateTime.now(), l10n),
        ),
        findsOneWidget,
      );
    });
  });

  testWidgets('a row pushed out of the list before it could crumble lets go '
      'of its picture and does not crumble later', (tester) async {
    final timeline = await openRoom(tester);
    final burst = [
      for (var index = 0; index < 120; index++)
        _message('new$index', 'New message $index'),
    ];

    timeline.replaceMessages([_above, _deleted(_target), _below]);
    await tester.idle();
    timeline.replaceMessages([_above, _deleted(_target), _below, ...burst]);
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('New message 119'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('history-message-target')),
      findsNothing,
      reason: 'the burst pushed the row out before it was built again',
    );

    await deliver(tester, timeline, [_above, _deleted(_target), _below]);
    expect(find.textContaining('You deleted a message'), findsOneWidget);
    expect(_dissolving('target'), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
  });
}
