import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!room:localhost';

class _FakeNative extends FakeNative {
  _FakeNative()
    : super(
        responses: {
          ...chatRoomResponses,
          'timeline_unloaded_oldest_unread_event': null,
        },
      );

  set unloadedOldestUnreadEvent(String eventId) =>
      responses['timeline_unloaded_oldest_unread_event'] = eventId;

  /// How many `mark_room_read_up_to` commands fail before they succeed.
  int failingReads = 0;

  List<Map<String, Object?>> get readPositions =>
      argsOf('mark_room_read_up_to');

  @override
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    if (name == 'mark_room_read_up_to' && failingReads > 0) {
      failingReads--;
      return const NativeCommandResult(
        ok: false,
        error: 'offline',
        json: null,
        bytes: null,
      );
    }
    return super.onCommand(name, args, payload);
  }
}

ChatMessage _message(
  int index, {
  String? body,
  ChatRedaction? redaction,
  bool isMe = false,
  bool isHighlighted = false,
  bool isSystem = false,
}) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: isMe ? '@me:localhost' : '@l249_bob:localhost',
  senderName: isMe ? 'me' : 'bob',
  body: body ?? 'message #$index.',
  timestamp: DateTime(2026, 11, 3, 12, index ~/ 60, index % 60),
  content: switch ((redaction, isSystem)) {
    (final redaction?, _) => RedactedContent(redaction),
    (null, true) => const RoomEventContent(
      RoomEvent(kind: RoomEventKind.roomNameChanged, senderName: 'bob'),
    ),
    (null, false) => TextContent.text,
  },
  isMe: isMe,
  isHighlighted: isHighlighted,
);

ChatMessage _deleted(ChatMessage message) => _message(
  int.parse(message.id.replaceFirst('id', '')),
  redaction: const ChatRedaction(),
);

/// Far older than the live timeline holds.
ChatMessage _old(int index) => ChatMessage(
  id: 'old$index',
  eventId: '\$old$index',
  senderId: '@l249_bob:localhost',
  senderName: 'bob',
  body: 'old #$index.',
  timestamp: DateTime(2026, 1, 1, 12, index ~/ 60, index % 60),
);

Map<String, Object?> _room({required int unreadCount}) => {
  'id': _roomId,
  'name': 'Room',
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 2,
  'joinedMembersCount': 2,
  'unreadCount': unreadCount,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

void main() {
  late _FakeNative native;
  final l10n = lookupAppLocalizations(const Locale('en'));

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    clearChatRoomCaches();
  });

  Future<void> pumpRoom(
    WidgetTester tester,
    ChatTimelineFactory timelineFactory, {
    bool showDeletedMessages = true,
    bool settle = true,
    String? threadRootEventId,
    Widget Function(Widget page)? host,
    Size size = const Size(600, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    if (!showDeletedMessages) {
      // Outside the fake async zone, whose microtasks would hold up the
      // write.
      await tester.runAsync(() => settings.setShowDeletedMessages(false));
    }
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: (host ?? (page) => page)(
            ChatRoomPage(
              key: UniqueKey(),
              roomId: _roomId,
              roomName: 'Room',
              threadRootEventId: threadRootEventId,
              timelineFactory: timelineFactory,
            ),
          ),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    }
  }

  Finder messageText(String body) {
    final [kind, number] = body.split(' ');
    return find.textContaining('$kind #$number.', findRichText: true);
  }

  Rect listRect(WidgetTester tester) =>
      tester.getRect(find.byType(Scrollable).first);

  bool isOnScreen(WidgetTester tester, Finder finder) {
    if (finder.evaluate().isEmpty) {
      return false;
    }
    final rect = tester.getRect(finder.first);
    final list = listRect(tester);
    return rect.bottom > list.top && rect.top < list.bottom;
  }

  ScrollPosition scrollPosition(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable).first).position;

  ChatTimelineFactory onlyLive(ChatTimelineSource live) =>
      (roomId, {threadRootEventId, focusedEventId}) => live;

  testWidgets('a room with unread messages opens at the oldest of them under '
      'a divider', (tester) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
      readMarkerMessageId: 'id30',
    );
    await pumpRoom(tester, onlyLive(live));

    final divider = find.text(l10n.messageListNewMessages);
    expect(divider, findsOneWidget);
    final dividerRect = tester.getRect(divider);
    expect(dividerRect.top, greaterThanOrEqualTo(listRect(tester).top));
    expect(dividerRect.top, lessThan(listRect(tester).top + 60));
    expect(
      tester.getRect(messageText('message 30')).top,
      greaterThan(dividerRect.bottom),
    );
    expect(isOnScreen(tester, messageText('message 29')), isFalse);
    expect(isOnScreen(tester, messageText('message 59')), isFalse);

    // Only what is on screen was read, never the newest message.
    final reads = native.readPositions;
    expect(reads, isNotEmpty);
    expect(reads.last['reachedLatest'], isFalse);
    final readUpTo = int.parse(
      (reads.last['eventId']! as String).replaceFirst(r'$event', ''),
    );
    expect(readUpTo, greaterThanOrEqualTo(30));
    expect(readUpTo, lessThan(59));
    expect(isOnScreen(tester, messageText('message $readUpTo')), isTrue);
  });

  testWidgets('reading on moves the read position up to the newest message', (
    tester,
  ) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
      readMarkerMessageId: 'id30',
    );
    await pumpRoom(tester, onlyLive(live));
    final firstRead = native.readPositions.last['eventId']! as String;

    await tester.drag(find.byType(Scrollable).first, const Offset(0, -300));
    await tester.pumpAndSettle();

    final afterScroll = native.readPositions.last;
    expect(afterScroll['eventId'], isNot(firstRead));
    expect(afterScroll['reachedLatest'], isFalse);

    await tester.drag(find.byType(Scrollable).first, const Offset(0, -3000));
    await tester.pumpAndSettle();

    expect(native.readPositions.last, {
      'roomId': _roomId,
      'eventId': r'$event59',
      'reachedLatest': true,
      'showsDeletedMessages': true,
    });
    // The divider stays where the unread messages started.
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(live.readMarkerMessageId, 'id30');
  });

  testWidgets('a read room opens at the newest message without a divider', (
    tester,
  ) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    await pumpRoom(tester, onlyLive(live));

    expect(find.text(l10n.messageListNewMessages), findsNothing);
    expect(isOnScreen(tester, messageText('message 59')), isTrue);
    expect(scrollPosition(tester).pixels, 0);
    expect(native.readPositions.last, {
      'roomId': _roomId,
      'eventId': r'$event59',
      'reachedLatest': true,
      'showsDeletedMessages': true,
    });
  });

  testWidgets('the divider stays put while new messages arrive', (
    tester,
  ) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
      readMarkerMessageId: 'id30',
    );
    await pumpRoom(tester, onlyLive(live));
    final dividerTop = tester
        .getRect(find.text(l10n.messageListNewMessages))
        .top;

    // Sync moving the marker along as the user reads must not move it.
    live
      ..readMarkerMessageId = 'id40'
      ..replaceMessages([...live.messages, _message(60), _message(61)]);
    await tester.pumpAndSettle();

    // The list keeps its rows to within a sub-pixel rounding when newer
    // rows are added below.
    expect(
      tester.getRect(find.text(l10n.messageListNewMessages)).top,
      moreOrLessEquals(dividerTop, epsilon: 2),
    );
    expect(
      tester.getRect(messageText('message 30')).top,
      greaterThan(dividerTop),
    );
    expect(native.readPositions.last['reachedLatest'], isFalse);
  });

  testWidgets('a read room reopens where the user left it', (tester) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    await pumpRoom(tester, onlyLive(live));
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 1200));
    await tester.pumpAndSettle();
    final shown = [
      for (var i = 0; i < 60; i++)
        if (isOnScreen(tester, messageText('message $i'))) i,
    ];
    final newestShownTop = tester
        .getRect(messageText('message ${shown.last}'))
        .top;
    expect(shown, isNot(contains(59)));

    await tester.pumpWidget(const SizedBox());
    await pumpRoom(tester, onlyLive(live));

    expect(
      tester.getRect(messageText('message ${shown.last}')).top,
      moreOrLessEquals(newestShownTop, epsilon: 1),
    );
    expect(find.text(l10n.messageListNewMessages), findsNothing);
  });

  testWidgets('unread messages win over the position left', (tester) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    await pumpRoom(tester, onlyLive(live));
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 1200));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());

    live.readMarkerMessageId = 'id40';
    await pumpRoom(tester, onlyLive(live));

    final dividerTop = tester
        .getRect(find.text(l10n.messageListNewMessages))
        .top;
    expect(dividerTop, lessThan(listRect(tester).top + 60));
    expect(isOnScreen(tester, messageText('message 40')), isTrue);
    expect(isOnScreen(tester, messageText('message 39')), isFalse);
  });

  testWidgets('unread messages older than the loaded ones open in a focused '
      'timeline', (tester) async {
    native.unloadedOldestUnreadEvent = r'$old10';
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    final focused = <FakeTimeline>[];
    await pumpRoom(tester, (roomId, {threadRootEventId, focusedEventId}) {
      if (focusedEventId == null) {
        return live;
      }
      final timeline = FakeTimeline(
        messages: [for (var i = 0; i <= 40; i++) _old(i)],
        focusedEventId: focusedEventId,
        readMarkerMessageId: 'old11',
      );
      focused.add(timeline);
      return timeline;
    });

    expect(focused.single.focusedEventId, r'$old10');
    final divider = find.text(l10n.messageListNewMessages);
    expect(divider, findsOneWidget);
    expect(tester.getRect(divider).top, lessThan(listRect(tester).top + 60));
    expect(isOnScreen(tester, messageText('old 11')), isTrue);
    expect(isOnScreen(tester, messageText('message 59')), isFalse);
    expect(native.readPositions, isNotEmpty);
    expect(native.readPositions.last['reachedLatest'], isFalse);
    expect(
      native.readPositions.every(
        (read) => (read['eventId']! as String).startsWith(r'$old'),
      ),
      isTrue,
    );
  });

  testWidgets('the room stays hidden until it is placed at the unread '
      'messages, never showing the newest ones first', (tester) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
      readMarkerMessageId: 'id30',
    );
    await pumpRoom(tester, onlyLive(live), settle: false);

    var framesHidden = 0;
    for (var frame = 0; frame < 30; frame++) {
      await tester.pump();
      final isHidden = tester
          .widgetList<Visibility>(
            find.ancestor(
              of: find.byType(Scrollable).first,
              matching: find.byType(Visibility),
            ),
          )
          .any((visibility) => !visibility.visible);
      if (isHidden) {
        framesHidden++;
      } else if (find.byType(Scrollable).evaluate().isNotEmpty) {
        expect(isOnScreen(tester, messageText('message 59')), isFalse);
      }
    }
    await tester.pumpAndSettle();

    expect(framesHidden, greaterThan(0));
    expect(isOnScreen(tester, messageText('message 30')), isTrue);
    expect(isOnScreen(tester, messageText('message 59')), isFalse);
  });

  testWidgets('a hidden deleted oldest unread message moves the divider to '
      'the next one', (tester) async {
    final messages = [for (var i = 0; i < 60; i++) _message(i)];
    messages[30] = _deleted(messages[30]);
    final live = FakeTimeline(messages: messages, readMarkerMessageId: 'id30');
    await pumpRoom(tester, onlyLive(live), showDeletedMessages: false);

    final divider = find.text(l10n.messageListNewMessages);
    expect(divider, findsOneWidget);
    expect(tester.getRect(divider).top, lessThan(listRect(tester).top + 60));
    expect(
      tester.getRect(messageText('message 31')).top,
      greaterThan(tester.getRect(divider).bottom),
    );
    expect(native.readPositions.last['reachedLatest'], isFalse);

    // Deleted while shown, the divider moves on with the user's choice.
    live.replaceMessages([
      for (final message in live.messages)
        message.id == 'id31' ? _deleted(message) : message,
    ]);
    await tester.pumpAndSettle();

    expect(find.text(l10n.messageListNewMessages), findsOneWidget);
    expect(
      tester.getRect(messageText('message 32')).top,
      greaterThan(
        tester.getRect(find.text(l10n.messageListNewMessages)).bottom,
      ),
    );
  });

  testWidgets('a message taller than the viewport is read only once both its '
      'edges were shown', (tester) async {
    final tall = _message(
      59,
      body: 'message #59.\n${List.filled(120, 'line').join('\n')}',
    );
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 59; i++) _message(i), tall],
    );
    await pumpRoom(tester, onlyLive(live));

    // Only its lower part is on screen.
    expect(
      native.readPositions.where((read) => read['eventId'] == r'$event59'),
      isEmpty,
    );

    final tallHeight = tester.getRect(messageText('message 59')).height;
    final viewportHeight = tester.getRect(find.byType(Scrollable).first).height;
    // Brings its top edge on screen while its bottom edge leaves it.
    await tester.drag(
      find.byType(Scrollable).first,
      Offset(0, tallHeight - viewportHeight / 2),
    );
    await tester.pumpAndSettle();
    expect(
      native.readPositions.where((read) => read['eventId'] == r'$event59'),
      isEmpty,
    );

    await tester.drag(
      find.byType(Scrollable).first,
      Offset(0, -tallHeight * 2),
    );
    await tester.pumpAndSettle();
    expect(native.readPositions.last, {
      'roomId': _roomId,
      'eventId': r'$event59',
      'reachedLatest': true,
      'showsDeletedMessages': true,
    });
  });

  testWidgets('messages arriving mid-scroll are read from where the scroll '
      'stops', (tester) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
      readMarkerMessageId: 'id30',
    );
    await pumpRoom(tester, onlyLive(live));
    final readsBefore = native.readPositions.length;

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(Scrollable).first),
    );
    for (var step = 0; step < 10; step++) {
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
    }
    live.replaceMessages([...live.messages, _message(60)]);
    await tester.pump();
    await tester.pump();

    expect(native.readPositions, hasLength(readsBefore));

    await gesture.up();
    await tester.pumpAndSettle();

    expect(native.readPositions.length, greaterThan(readsBefore));
    final readUpTo = native.readPositions.last['eventId']! as String;
    final readIndex = int.parse(readUpTo.replaceFirst(r'$event', ''));
    expect(isOnScreen(tester, messageText('message $readIndex')), isTrue);
  });

  group('while the user cannot be looking at the window', () {
    const lifecycleOrder = [
      AppLifecycleState.resumed,
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];

    /// Goes through the states in between, as platforms do.
    void moveLifecycleTo(WidgetTester tester, AppLifecycleState target) {
      final binding = tester.binding;
      final from = lifecycleOrder.indexOf(
        binding.lifecycleState ?? AppLifecycleState.resumed,
      );
      final to = lifecycleOrder.indexOf(target);
      final steps = from <= to
          ? lifecycleOrder.sublist(from, to + 1)
          : lifecycleOrder.sublist(to, from + 1).reversed;
      steps.forEach(binding.handleAppLifecycleStateChanged);
    }

    void leaveWindow(WidgetTester tester, AppLifecycleState state) {
      moveLifecycleTo(tester, state);
      addTearDown(() => moveLifecycleTo(tester, AppLifecycleState.resumed));
    }

    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      testWidgets('a message arriving ${state.name} is read on resuming', (
        tester,
      ) async {
        final live = FakeTimeline(
          messages: [for (var i = 0; i < 5; i++) _message(i)],
        );
        await pumpRoom(tester, onlyLive(live));
        final readsBefore = native.readPositions.length;

        leaveWindow(tester, state);
        await tester.pump();
        live.replaceMessages([...live.messages, _message(5)]);
        await tester.pump();
        await tester.pump();
        expect(native.readPositions, hasLength(readsBefore));

        moveLifecycleTo(tester, AppLifecycleState.resumed);
        await tester.pumpAndSettle();

        expect(native.readPositions, hasLength(readsBefore + 1));
        expect(native.readPositions.last, {
          'roomId': _roomId,
          'eventId': r'$event5',
          'reachedLatest': true,
          'showsDeletedMessages': true,
        });
      });
    }

    testWidgets('scrolling reports nothing until the window is back, and '
        'then from where it stopped', (tester) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 60; i++) _message(i)],
        readMarkerMessageId: 'id30',
      );
      await pumpRoom(tester, onlyLive(live));
      final readsBefore = native.readPositions.length;

      leaveWindow(tester, AppLifecycleState.inactive);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(native.readPositions, hasLength(readsBefore));

      moveLifecycleTo(tester, AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(native.readPositions, hasLength(readsBefore + 1));
      final readUpTo = (native.readPositions.last['eventId']! as String)
          .replaceFirst(r'$event', '');
      expect(isOnScreen(tester, messageText('message $readUpTo')), isTrue);
    });

    testWidgets('coming back while scrolled up does not read what arrived '
        'below the viewport', (tester) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 60; i++) _message(i)],
      );
      await pumpRoom(tester, onlyLive(live));
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 600));
      await tester.pumpAndSettle();

      leaveWindow(tester, AppLifecycleState.inactive);
      await tester.pump();
      live.replaceMessages([...live.messages, _message(60)]);
      await tester.pumpAndSettle();
      moveLifecycleTo(tester, AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(
        native.readPositions.map((read) => read['eventId']),
        isNot(contains(r'$event60')),
      );
    });

    testWidgets('a room that opens meanwhile reads nothing until the window '
        'is back', (tester) async {
      leaveWindow(tester, AppLifecycleState.inactive);
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 5; i++) _message(i)],
      );
      await pumpRoom(tester, onlyLive(live));
      expect(native.readPositions, isEmpty);

      moveLifecycleTo(tester, AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(native.readPositions.last['eventId'], r'$event4');
    });

    testWidgets('a room that counts something unread again is read to its '
        'end on resuming', (tester) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 5; i++) _message(i)],
      );
      await pumpRoom(tester, onlyLive(live));
      final readsBefore = native.readPositions.length;

      leaveWindow(tester, AppLifecycleState.inactive);
      await tester.pump();
      native.emitRoom(_room(unreadCount: 1));
      await tester.pumpAndSettle();
      expect(native.readPositions, hasLength(readsBefore));

      moveLifecycleTo(tester, AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(native.readPositions, hasLength(readsBefore + 1));
      expect(native.readPositions.last, {
        'roomId': _roomId,
        'eventId': r'$event4',
        'reachedLatest': true,
        'showsDeletedMessages': true,
      });
    });
  });

  group('while another route covers the room', () {
    NavigatorState navigator(WidgetTester tester) =>
        tester.state<NavigatorState>(find.byType(Navigator));

    Future<void> expectReadOnlyAfterPopping(
      WidgetTester tester,
      FakeTimeline live,
      void Function(BuildContext navigatorContext) cover,
    ) async {
      final readsBefore = native.readPositions.length;

      cover(navigator(tester).context);
      await tester.pumpAndSettle();
      live.replaceMessages([...live.messages, _message(5)]);
      await tester.pumpAndSettle();
      expect(native.readPositions, hasLength(readsBefore));

      navigator(tester).pop();
      await tester.pumpAndSettle();

      expect(native.readPositions, hasLength(readsBefore + 1));
      expect(native.readPositions.last, {
        'roomId': _roomId,
        'eventId': r'$event5',
        'reachedLatest': true,
        'showsDeletedMessages': true,
      });
    }

    testWidgets('a message arriving under a page is read on returning', (
      tester,
    ) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 5; i++) _message(i)],
      );
      await pumpRoom(tester, onlyLive(live));

      await expectReadOnlyAfterPopping(
        tester,
        live,
        (context) => unawaited(
          Navigator.of(context)
              .push(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
        ),
      );
    });

    testWidgets('a message arriving under a dialog is read on closing it', (
      tester,
    ) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 5; i++) _message(i)],
      );
      await pumpRoom(tester, onlyLive(live));

      await expectReadOnlyAfterPopping(
        tester,
        live,
        (context) => unawaited(
          showDialog<void>(
            context: context,
            builder: (_) => const AlertDialog(title: Text('Covering')),
          ),
        ),
      );
    });

    testWidgets('returning while scrolled up does not read what arrived '
        'below the viewport', (tester) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 60; i++) _message(i)],
      );
      await pumpRoom(tester, onlyLive(live));
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 600));
      await tester.pumpAndSettle();

      unawaited(
        navigator(tester)
            .push(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
      );
      await tester.pumpAndSettle();
      live.replaceMessages([...live.messages, _message(60)]);
      await tester.pumpAndSettle();
      navigator(tester).pop();
      await tester.pumpAndSettle();

      expect(
        native.readPositions.map((read) => read['eventId']),
        isNot(contains(r'$event60')),
      );
    });

    testWidgets('a pane beside the room in the same route does not cover it', (
      tester,
    ) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 5; i++) _message(i)],
      );
      await pumpRoom(
        tester,
        onlyLive(live),
        host: (page) => Row(
          children: [
            const SizedBox(width: 200),
            Expanded(child: page),
          ],
        ),
      );

      live.replaceMessages([...live.messages, _message(5)]);
      await tester.pumpAndSettle();

      expect(native.readPositions.last['eventId'], r'$event5');
    });
  });

  group('while a thread took over the room area', () {
    const wide = Size(1100, 900);
    const narrow = Size(700, 900);

    ChatMessage threadRoot(int index) => ChatMessage(
      id: 'id$index',
      eventId: '\$event$index',
      senderId: '@l249_bob:localhost',
      senderName: 'bob',
      body: 'message #$index.',
      timestamp: DateTime(2026, 11, 3, 12, 0, index),
      threadSummary: const ChatThreadSummary(replyCount: 2),
    );

    Future<FakeTimeline> openThreadBesideRoom(WidgetTester tester) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 4; i++) _message(i), threadRoot(4)],
      );
      final thread = FakeTimeline(messages: [_message(100)]);
      await pumpRoom(
        tester,
        (roomId, {threadRootEventId, focusedEventId}) =>
            threadRootEventId == null ? live : thread,
        size: wide,
      );
      await tester.tap(find.textContaining('2 replies', findRichText: true));
      await tester.pumpAndSettle();
      expect(find.byTooltip(l10n.chatHeaderCloseThread), findsOneWidget);
      return live;
    }

    Future<void> setWidth(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
    }

    testWidgets('a message arriving is read once the window is wide enough '
        'to show the room again', (tester) async {
      final live = await openThreadBesideRoom(tester);
      final readsBefore = native.readPositions.length;

      await setWidth(tester, narrow);
      live.replaceMessages([...live.messages, _message(5)]);
      await tester.pumpAndSettle();
      expect(native.readPositions, hasLength(readsBefore));

      await setWidth(tester, wide);

      expect(native.readPositions, hasLength(readsBefore + 1));
      expect(native.readPositions.last, {
        'roomId': _roomId,
        'eventId': r'$event5',
        'reachedLatest': true,
        'showsDeletedMessages': true,
      });
    });

    testWidgets('a message arriving is read once the thread is closed', (
      tester,
    ) async {
      final live = await openThreadBesideRoom(tester);
      final readsBefore = native.readPositions.length;

      await setWidth(tester, narrow);
      live.replaceMessages([...live.messages, _message(5)]);
      await tester.pumpAndSettle();
      expect(native.readPositions, hasLength(readsBefore));

      await tester.tap(find.byTooltip(l10n.chatHeaderCloseThread));
      await tester.pumpAndSettle();

      expect(native.readPositions.last['eventId'], r'$event5');
    });

    testWidgets('the room beside the thread goes on reading', (tester) async {
      final live = await openThreadBesideRoom(tester);

      live.replaceMessages([...live.messages, _message(5)]);
      await tester.pumpAndSettle();

      expect(native.readPositions.last['eventId'], r'$event5');
    });
  });

  testWidgets('a read position the hub failed to take is sent again', (
    tester,
  ) async {
    native.failingReads = 1;
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    await pumpRoom(tester, onlyLive(live));
    expect(native.readPositions.single['eventId'], r'$event59');

    await tester.drag(find.byType(Scrollable).first, const Offset(0, 300));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -600));
    await tester.pumpAndSettle();

    expect(native.readPositions.last, {
      'roomId': _roomId,
      'eventId': r'$event59',
      'reachedLatest': true,
      'showsDeletedMessages': true,
    });
    expect(
      native.readPositions.where((read) => read['eventId'] == r'$event59'),
      hasLength(2),
    );
  });

  testWidgets('a room that hides deleted messages reports the newest message '
      'it shows as the newest, and that it hides them', (tester) async {
    final messages = [for (var i = 0; i < 5; i++) _message(i)];
    messages[4] = _deleted(messages[4]);
    final live = FakeTimeline(messages: messages);
    await pumpRoom(tester, onlyLive(live), showDeletedMessages: false);

    expect(native.readPositions.last, {
      'roomId': _roomId,
      'eventId': r'$event3',
      'reachedLatest': true,
      'showsDeletedMessages': false,
    });
  });

  group('a room read to its end that counts something unread again', () {
    Future<void> readToItsEnd(WidgetTester tester) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 60; i++) _message(i)],
      );
      await pumpRoom(tester, onlyLive(live));
      expect(native.readPositions.single['reachedLatest'], isTrue);
    }

    testWidgets('reports its newest message again, as no new message shows '
        'what was counted', (tester) async {
      await readToItsEnd(tester);

      native.emitRoom(_room(unreadCount: 1));
      await tester.pumpAndSettle();

      expect(native.readPositions, hasLength(2));
      expect(native.readPositions.last, {
        'roomId': _roomId,
        'eventId': r'$event59',
        'reachedLatest': true,
        'showsDeletedMessages': true,
      });
    });

    testWidgets('reports nothing for a count that stays', (tester) async {
      await readToItsEnd(tester);
      native.emitRoom(_room(unreadCount: 1));
      await tester.pumpAndSettle();

      native.emitRoom({..._room(unreadCount: 1), 'name': 'Renamed'});
      await tester.pumpAndSettle();

      expect(native.readPositions, hasLength(2));
    });

    testWidgets('reports nothing while scrolled up, and its newest message '
        'once back at it', (tester) async {
      await readToItsEnd(tester);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 2000));
      await tester.pumpAndSettle();

      native.emitRoom(_room(unreadCount: 1));
      await tester.pumpAndSettle();
      expect(native.readPositions, hasLength(1));

      await tester.drag(find.byType(Scrollable).first, const Offset(0, -3000));
      await tester.pumpAndSettle();
      expect(native.readPositions, hasLength(2));
      expect(native.readPositions.last['eventId'], r'$event59');
    });
  });

  Finder newMessageCount(String label) =>
      find.descendant(of: find.byType(Badge), matching: find.text(label));

  /// Scrolls a read room up from its newest message, then lets [arriving]
  /// come in, which the hub marks unread from the first one of someone else.
  Future<FakeTimeline> scrolledUpWhile(
    WidgetTester tester,
    List<ChatMessage> arriving, {
    bool showDeletedMessages = true,
  }) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    await pumpRoom(
      tester,
      onlyLive(live),
      showDeletedMessages: showDeletedMessages,
    );
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 2000));
    await tester.pumpAndSettle();
    live
      ..readMarkerMessageId = arriving
          .firstWhere((message) => !message.isMe && !message.isDeleted)
          .id
      ..replaceMessages([...live.messages, ...arriving]);
    await tester.pumpAndSettle();
    return live;
  }

  group('the jump-to-bottom button', () {
    testWidgets('counts messages of others arriving while scrolled up, '
        'not own, deleted or state ones', (tester) async {
      await scrolledUpWhile(tester, [
        _message(60, isMe: true),
        _message(61),
        _deleted(_message(62)),
        _message(63),
        _message(64, body: 'bob changed the room name', isSystem: true),
      ]);

      expect(newMessageCount('2'), findsOneWidget);
      expect(
        find.bySemanticsLabel(l10n.chatRoomNewMessageCount(2)),
        findsOneWidget,
      );
    });

    testWidgets('keeps what a thread showed seen after the newest seen '
        'reply is hidden', (tester) async {
      final live = FakeTimeline(
        messages: [for (var i = 0; i < 60; i++) _message(i)],
      );
      await pumpRoom(
        tester,
        onlyLive(live),
        showDeletedMessages: false,
        threadRootEventId: r'$root',
      );
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 2000));
      await tester.pumpAndSettle();

      live.replaceMessages([
        for (var i = 0; i < 59; i++) _message(i),
        _deleted(_message(59)),
        _message(60),
        _message(61),
      ]);
      await tester.pumpAndSettle();

      expect(newMessageCount('2'), findsOneWidget);
    });

    testWidgets('stops counting once the newest message is reached', (
      tester,
    ) async {
      await scrolledUpWhile(tester, [_message(60), _message(61)]);
      expect(newMessageCount('2'), findsOneWidget);

      await tester.tap(find.byTooltip(l10n.chatRoomScrollToBottom));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 2000));
      await tester.pumpAndSettle();

      expect(find.byTooltip(l10n.chatRoomScrollToBottom), findsOneWidget);
      expect(
        find.descendant(of: find.byType(Badge), matching: find.byType(Text)),
        findsNothing,
      );
    });

    testWidgets('stops counting what was read on another device', (
      tester,
    ) async {
      final live = await scrolledUpWhile(tester, [_message(60), _message(61)]);
      expect(newMessageCount('2'), findsOneWidget);

      live
        ..readMarkerMessageId = 'id61'
        ..notifyChanged();
      await tester.pumpAndSettle();
      expect(newMessageCount('1'), findsOneWidget);

      live
        ..readMarkerMessageId = null
        ..notifyChanged();
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: find.byType(Badge), matching: find.byType(Text)),
        findsNothing,
      );
    });

    testWidgets('shows more than 99 messages as 99+', (tester) async {
      await scrolledUpWhile(tester, [
        for (var i = 60; i < 180; i++) _message(i),
      ]);

      expect(newMessageCount('99+'), findsOneWidget);
      expect(
        find.bySemanticsLabel(l10n.chatRoomManyNewMessages),
        findsOneWidget,
      );
    });
  });

  testWidgets('a message that mentions the user stands out from the others', (
    tester,
  ) async {
    final live = FakeTimeline(
      messages: [
        for (var i = 0; i < 3; i++) _message(i),
        _message(3, isHighlighted: true),
      ],
    );
    await pumpRoom(tester, onlyLive(live));

    BoxDecoration? bubbleOf(String body) {
      final container = tester.widget<Container>(
        find
            .ancestor(of: messageText(body), matching: find.byType(Container))
            .first,
      );
      return container.decoration as BoxDecoration?;
    }

    Color? bodyColorOf(String body) {
      final [kind, number] = body.split(' ');
      Color? colorOf(InlineSpan span, Color? inherited) {
        final color = span.style?.color ?? inherited;
        if (span is! TextSpan) {
          return null;
        }
        if (span.text?.contains('$kind #$number.') ?? false) {
          return color;
        }
        for (final child in span.children ?? const <InlineSpan>[]) {
          final found = colorOf(child, color);
          if (found != null) {
            return found;
          }
        }
        return null;
      }

      return colorOf(
        tester.widget<RichText>(messageText(body).first).text,
        null,
      );
    }

    final colorScheme = Theme.of(tester.element(find.byType(Scaffold).first))
        .colorScheme;
    expect(bubbleOf('message 3')?.color, colorScheme.tertiaryContainer);
    expect(bubbleOf('message 3')?.border, isNull);
    expect(bodyColorOf('message 3'), colorScheme.onTertiaryContainer);
    expect(bubbleOf('message 2')?.color, colorScheme.surfaceContainerHigh);
    expect(bodyColorOf('message 2'), colorScheme.onSurface);
  });
}
