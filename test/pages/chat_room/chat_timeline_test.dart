import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/chat_sounds.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

import '../../support/builders.dart';
import '../../support/chat_room_parts.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

const _roomId = '!timeline:localhost';

ChatMessage _message(int index, {bool isMe = false, bool isDeleted = false}) =>
    chatMessage(
      id: 'm$index',
      eventId: '\$m$index',
      senderId: isMe ? '@me:localhost' : '@ann:localhost',
      body: 'message $index',
      isMe: isMe,
      content: isDeleted
          ? const RedactedContent(ChatRedaction())
          : TextContent.text,
      timestamp: DateTime(2026, 11, 20, 10, index),
    );

List<ChatMessage> _messages(Iterable<int> indices) => [
  for (final index in indices) _message(index),
];

List<String> _ids(List<ChatMessage> messages) => [
  for (final message in messages) message.id,
];

Map<String, Object?> _pinned(List<String> eventIds) => {
  'roomId': _roomId,
  'canPin': true,
  'isLoading': false,
  'messages': [
    for (final eventId in eventIds)
      {'eventId': eventId, 'message': null, 'isRedacted': false},
  ],
};

/// The timeline shows the live messages or a focused timeline with no page
/// around it. There is no list to scroll, so these tests are about which
/// messages are shown, which timeline they come from and what the page is
/// asked for on the way.
void main() {
  late FakeNative native;
  late FakeChatRoomEffects effects;
  late FakeTimeline live;
  late List<FakeTimeline> focused;
  late FakeTimeline Function(String focusedEventId) makeFocused;
  late int opens;

  setUp(() {
    native = FakeNative(
      responses: {...chatRoomResponses, 'pinned_messages': _pinned(const [])},
    );
    MeteorNative.instanceForTesting = native;
    effects = FakeChatRoomEffects();
    live = FakeTimeline(messages: _messages([10, 11, 12]));
    focused = [];
    opens = 0;
    makeFocused = (eventId) =>
        FakeTimeline(messages: _messages([1, 2, 3]), focusedEventId: eventId);
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
    clearTimelineCaches();
  });

  ChatTimelineSource factory(
    String roomId, {
    String? threadRootEventId,
    String? focusedEventId,
  }) {
    if (focusedEventId == null) {
      opens++;
      return live;
    }
    final timeline = makeFocused(focusedEventId);
    focused.add(timeline);
    return timeline;
  }

  Future<ChatRoomParts> open(
    WidgetTester tester, {
    bool showDeletedMessages = true,
    VoidCallback? onMessagesApplied,
    bool disposesAtEnd = true,
  }) async {
    final parts = openChatRoomParts(
      effects: effects,
      roomId: _roomId,
      timelineFactory: factory,
      showDeletedMessages: showDeletedMessages,
      onMessagesApplied: onMessagesApplied,
      disposesAtEnd: disposesAtEnd,
    );
    await tester.pump();
    return parts;
  }

  /// A frame, as the page draws one when the timeline told it of a change;
  /// with no page, nothing else asks for it.
  Future<void> frame(WidgetTester tester) {
    tester.binding.scheduleFrame();
    return tester.pump();
  }

  /// Lets a jump's requests answer and the list be placed.
  Future<void> settle(WidgetTester tester) async {
    await frame(tester);
    await frame(tester);
  }

  group('a snapshot of the live timeline', () {
    testChatRoomParts('is shown once the timeline is open, and the page is '
        'told', (tester) async {
      var applied = 0;
      final opening = Completer<FocusedTimelineOpening>();
      live = FakeTimeline(onOpen: () => opening.future)..messages = [];
      final parts = openChatRoomParts(
        effects: effects,
        roomId: _roomId,
        timelineFactory: factory,
        onMessagesApplied: () => applied++,
      );
      var notified = 0;
      parts.timeline.addListener(() => notified++);
      await tester.pump();
      final appliedWhileEmpty = applied;

      live.messages = _messages([10, 11, 12]);
      opening.complete(const FocusedTimelineOpening());
      await tester.pump();

      expect(parts.timeline.isLoading, isFalse);
      expect(_ids(parts.timeline.messages), ['m10', 'm11', 'm12']);
      expect(applied, appliedWhileEmpty + 1);
      expect(notified, greaterThan(0));
      expect(parts.timeline.hasOpenFailed, isFalse);
    });

    testChatRoomParts('bumps what the list and the open lists of a message '
        'follow', (tester) async {
      final parts = await open(tester);
      final dataRevision = parts.timeline.messageDataRevision;
      final changes = parts.timelineChanges.value;

      live.replaceMessages([...live.messages, _message(13)]);
      await tester.pump();

      expect(_ids(parts.timeline.messages).last, 'm13');
      expect(parts.timeline.messageDataRevision, dataRevision + 1);
      expect(parts.timelineChanges.value, changes + 1);
    });

    testChatRoomParts('with one more message at its end has that one enter, '
        'for as long as its row takes to build', (tester) async {
      final parts = await open(tester);

      live.replaceMessages([...live.messages, _message(13)]);
      await tester.idle();
      expect(parts.timeline.enteringMessageId, 'm13');

      await frame(tester);
      expect(parts.timeline.enteringMessageId, isNull);
    });

    testChatRoomParts('with several more messages has none of them enter', (
      tester,
    ) async {
      final parts = await open(tester);

      live.replaceMessages([...live.messages, _message(13), _message(14)]);
      await tester.idle();

      expect(parts.timeline.enteringMessageId, isNull);
      expect(_ids(parts.timeline.messages), hasLength(5));
    });

    testChatRoomParts('with older messages in front keeps what the list '
        'measured', (tester) async {
      final parts = await open(tester);
      final extentRevision = parts.timeline.messageExtentRevision;

      live.replaceMessages([_message(8), _message(9), ...live.messages]);
      await tester.pump();
      expect(_ids(parts.timeline.messages).first, 'm8');
      expect(parts.timeline.messageExtentRevision, extentRevision);

      live.replaceMessages([...live.messages, _message(13)]);
      await tester.pump();
      expect(parts.timeline.messageExtentRevision, extentRevision + 1);
    });

    testChatRoomParts('leaves out deleted messages for a user who hides '
        'them, though replies still find them', (tester) async {
      live = FakeTimeline(
        messages: [_message(10), _message(11, isDeleted: true), _message(12)],
      );

      final parts = await open(tester, showDeletedMessages: false);
      await tester.pump();

      expect(_ids(parts.timeline.messages), ['m10', 'm12']);
      expect(_ids(parts.timeline.timelineMessages), ['m10', 'm11', 'm12']);
    });

    testChatRoomParts('follows the setting for deleted messages when it '
        'changes', (tester) async {
      live = FakeTimeline(
        messages: [_message(10), _message(11, isDeleted: true), _message(12)],
      );
      final parts = await open(tester);
      expect(_ids(parts.timeline.messages), hasLength(3));

      parts.timeline.didChangeDependencies(
        isOnTopRoute: true,
        showDeletedMessages: false,
        animateMessageDeletion: true,
      );
      // Not while the page is building, which is when it tells.
      expect(_ids(parts.timeline.messages), hasLength(3));
      await frame(tester);

      expect(_ids(parts.timeline.messages), ['m10', 'm12']);
    });

    testChatRoomParts('lets the selection follow the messages shown', (
      tester,
    ) async {
      final parts = await open(tester);
      final selection = parts.messageActions.selection
        ..start(live.messages[0])
        ..toggle(live.messages[1]);

      live.replaceMessages([live.messages[1], live.messages[2]]);
      await tester.pump();

      expect(selection.isSelected('m10'), isFalse);
      expect(selection.isSelected('m11'), isTrue);
    });

    testChatRoomParts('no longer reaches parts that are gone', (tester) async {
      var applied = 0;
      final parts = await open(
        tester,
        onMessagesApplied: () => applied++,
        disposesAtEnd: false,
      );
      final appliedBefore = applied;

      parts.dispose(keepTimelineOpen: false);
      live.replaceMessages([...live.messages, _message(13)]);
      await tester.pump();

      expect(applied, appliedBefore);
      expect(live.isDisposed, isTrue);
    });
  });

  group('opening the timeline', () {
    testChatRoomParts('that fails says so in passing and is tried again '
        'once sync is back', (tester) async {
      var fails = true;
      live = FakeTimeline(
        messages: const [],
        onOpen: () async => fails
            ? throw StateError('no such room')
            : const FocusedTimelineOpening(),
      );
      final parts = await open(tester);
      await tester.pump();

      expect(parts.timeline.hasOpenFailed, isTrue);
      final failure = effects.failures.single;
      expect(failure.failure, RoomFailure.openTimeline);
      expect(failure.failure.visibility.name, 'background');
      expect(failure.details, contains('no such room'));
      expect(opens, 1);

      fails = false;
      native.emit('sync_state', {'state': 'syncing'});
      await tester.pump();
      native.emit('sync_state', {'state': 'idle'});
      await tester.pump();

      expect(opens, 2);
      expect(parts.timeline.hasOpenFailed, isFalse);
    });
  });

  group('jumping to a message', () {
    testChatRoomParts('that is loaded stays in the live timeline', (
      tester,
    ) async {
      final parts = await open(tester);

      parts.timeline.jumpToEvent(r'$m11');
      await settle(tester);

      expect(parts.timeline.isFocused, isFalse);
      expect(focused, isEmpty);
    });

    testChatRoomParts('that is not loaded shows a timeline loaded around '
        'it, until the user goes back to the newest messages', (tester) async {
      final parts = await open(tester);

      parts.timeline.jumpToEvent(r'$m2');
      await settle(tester);

      expect(focused.single.focusedEventId, r'$m2');
      expect(parts.timeline.isFocused, isTrue);
      expect(_ids(parts.timeline.messages), ['m1', 'm2', 'm3']);
      expect(parts.timeline.showJumpToBottomButton, isTrue);

      parts.timeline.jumpToBottom();
      await settle(tester);

      expect(parts.timeline.isFocused, isFalse);
      expect(_ids(parts.timeline.messages), ['m10', 'm11', 'm12']);
      expect(focused.single.isDisposed, isTrue);
      expect(live.isDisposed, isFalse);
    });

    testChatRoomParts('that cannot be loaded says so, as a tap that did '
        'nothing needs an answer', (tester) async {
      makeFocused = (eventId) => FakeTimeline(
        focusedEventId: eventId,
        onOpen: () async => throw const HubException('gone'),
      );
      final parts = await open(tester);

      parts.timeline.jumpToEvent(r'$m2');
      await settle(tester);

      final failure = effects.failures.single;
      expect(failure.failure, RoomFailure.jumpTargetUnavailable);
      expect(failure.failure.visibility.name, 'essential');
      expect(parts.timeline.isFocused, isFalse);
      expect(focused.single.isDisposed, isTrue);
    });

    testChatRoomParts('that turns out to be in a thread opens the thread at '
        'it', (tester) async {
      makeFocused = (eventId) => FakeTimeline(
        focusedEventId: eventId,
        onOpen: () async =>
            const FocusedTimelineOpening(threadRootEventId: r'$root'),
      );
      final parts = await open(tester);

      parts.timeline.jumpToEvent(r'$m2');
      await settle(tester);

      expect(effects.openedThreads.single, (
        rootEventId: r'$root',
        focusComposer: false,
        jumpToEventId: r'$m2',
      ));
      expect(parts.timeline.isFocused, isFalse);
      expect(focused.single.isDisposed, isTrue);
    });

    testChatRoomParts('whose answer comes after the parts are gone shows '
        'and says nothing', (tester) async {
      final opening = Completer<FocusedTimelineOpening>();
      makeFocused = (eventId) =>
          FakeTimeline(focusedEventId: eventId, onOpen: () => opening.future);
      final parts = await open(tester, disposesAtEnd: false);
      parts.timeline.jumpToEvent(r'$m2');
      await tester.pump();

      parts.dispose(keepTimelineOpen: false);
      opening.completeError(const HubException('gone'));
      await tester.pump();

      expect(effects.failures, isEmpty);
      expect(focused.single.isDisposed, isTrue);
    });
  });

  group('searching the messages', () {
    testChatRoomParts('shows the result the user chose, in the timeline '
        'that was loaded around it while the search was still open', (
      tester,
    ) async {
      final parts = await open(tester);
      final result = _message(2);
      effects
        ..searchResult = result
        ..beforeSearchReturns = (prepareResult, _) async {
          expect(await prepareResult(result), isTrue);
        };

      await parts.timeline.openMessageSearch();
      await settle(tester);

      expect(effects.asked, ['searchMessages']);
      expect(focused.single.focusedEventId, r'$m2');
      expect(focused.single.isDisposed, isFalse);
      expect(parts.timeline.isFocused, isTrue);
      expect(parts.timeline.focusedTimeline, same(focused.single));
    });

    testChatRoomParts('tells the search that a result cannot be shown, and '
        'lets go of what it loaded for one that was not chosen', (
      tester,
    ) async {
      final parts = await open(tester);
      late bool canShowGone;
      effects.beforeSearchReturns = (prepareResult, _) async {
        expect(await prepareResult(_message(2)), isTrue);
        makeFocused = (eventId) => FakeTimeline(
          focusedEventId: eventId,
          onOpen: () async => throw const HubException('gone'),
        );
        canShowGone = await prepareResult(_message(3));
      };

      await parts.timeline.openMessageSearch();
      await settle(tester);

      expect(canShowGone, isFalse);
      expect(focused, hasLength(2));
      expect(focused.every((timeline) => timeline.isDisposed), isTrue);
      expect(parts.timeline.isFocused, isFalse);
      expect(effects.failures, isEmpty);
    });

    testChatRoomParts('lets go of what it loaded for a result as soon as '
        'the search moves on from it, and does not show that afterwards', (
      tester,
    ) async {
      final parts = await open(tester);
      final result = _message(2);
      late bool wasDisposedWhileSearching;
      effects
        ..searchResult = result
        ..beforeSearchReturns = (prepareResult, discardPreparedResult) async {
          expect(await prepareResult(result), isTrue);
          expect(focused.single.isDisposed, isFalse);
          discardPreparedResult();
          wasDisposedWhileSearching = focused.single.isDisposed;
        };

      await parts.timeline.openMessageSearch();
      await settle(tester);

      expect(wasDisposedWhileSearching, isTrue);
      expect(focused, hasLength(2));
      expect(parts.timeline.focusedTimeline, same(focused.last));
      expect(focused.last.isDisposed, isFalse);
    });

    testChatRoomParts('lets go of what arrives for a result the search has '
        'moved on from by then', (tester) async {
      final parts = await open(tester);
      final opening = Completer<FocusedTimelineOpening>();
      makeFocused = (eventId) => FakeTimeline(
        messages: _messages([1, 2, 3]),
        focusedEventId: eventId,
        onOpen: () => opening.future,
      );
      late bool couldShow;
      effects.beforeSearchReturns =
          (prepareResult, discardPreparedResult) async {
            final preparing = prepareResult(_message(2));
            await tester.idle();
            discardPreparedResult();
            opening.complete(const FocusedTimelineOpening());
            couldShow = await preparing;
          };

      await parts.timeline.openMessageSearch();
      await settle(tester);

      expect(couldShow, isFalse);
      expect(focused.single.isDisposed, isTrue);
      expect(parts.timeline.isFocused, isFalse);
    });
  });

  group('the pinned messages', () {
    testChatRoomParts('are loaded with the room and follow what sync tells', (
      tester,
    ) async {
      native.responses['pinned_messages'] = _pinned([r'$m11']);
      final parts = await open(tester);

      expect(parts.timeline.pinnedMessages?.messages.single.eventId, r'$m11');

      native.emit('pinned_messages', _pinned([r'$m11', r'$m12']));
      await tester.pump();
      expect(parts.timeline.pinnedMessages?.messages, hasLength(2));
    });

    testChatRoomParts('open as a page, and the one chosen there is jumped '
        'to and becomes the one the banner shows', (tester) async {
      native.responses['pinned_messages'] = _pinned([r'$m2', r'$m11']);
      final parts = await open(tester);
      effects.pickedPinnedEventId = r'$m2';

      await parts.timeline.openPinnedMessages();
      await settle(tester);

      expect(effects.shownPinnedMessages.single.messages, hasLength(2));
      expect(parts.timeline.pinnedBannerSelection.selectedEventId, r'$m2');
      expect(focused.single.focusedEventId, r'$m2');
      expect(parts.timeline.isFocused, isTrue);
    });

    testChatRoomParts('closed without choosing any leave the timeline as '
        'it was', (tester) async {
      native.responses['pinned_messages'] = _pinned([r'$m2']);
      final parts = await open(tester);

      await parts.timeline.openPinnedMessages();
      await settle(tester);

      expect(effects.shownPinnedMessages, hasLength(1));
      expect(focused, isEmpty);
    });
  });

  group('jumping to a date', () {
    testChatRoomParts('offers the days up to today and loads the timeline '
        'around the first message of the one picked', (tester) async {
      native.responses
        ..['jump_to_date_supported'] = true
        ..['room_event_at'] = r'$m2';
      final parts = await open(tester);
      effects.pickedDate = DateTime(2026, 10, 3, 15, 30);

      await parts.timeline.pickDateToJumpTo();
      await settle(tester);

      final offered = effects.offeredDates.single;
      final now = DateTime.now();
      expect(offered.lastDate, DateTime(now.year, now.month, now.day));
      expect(offered.initialDate.isAfter(offered.lastDate), isFalse);
      expect(native.argsOf('room_event_at'), hasLength(1));
      expect(focused.single.focusedEventId, r'$m2');
      expect(parts.timeline.isFocused, isTrue);
    });

    testChatRoomParts('asks for nothing when the user picks no day', (
      tester,
    ) async {
      native.responses['jump_to_date_supported'] = true;
      final parts = await open(tester);

      await parts.timeline.pickDateToJumpTo();
      await settle(tester);

      expect(effects.offeredDates, hasLength(1));
      expect(native.argsOf('room_event_at'), isEmpty);
    });

    testChatRoomParts('is no longer offered once the server turned out not '
        'to do it, which is said once', (tester) async {
      native.responses['jump_to_date_supported'] = false;
      final parts = await open(tester);
      expect(parts.timeline.canJumpToDate, isTrue);

      await parts.timeline.pickDateToJumpTo();
      await parts.timeline.pickDateToJumpTo();

      expect(parts.timeline.canJumpToDate, isFalse);
      expect(effects.offeredDates, isEmpty);
      expect(effects.notices, [
        (notice: RoomNotice.jumpToDateUnsupported, count: 1),
      ]);
    });

    testChatRoomParts('that the server could not answer says so', (
      tester,
    ) async {
      native.responses
        ..['jump_to_date_supported'] = true
        ..['room_event_at'] = commandFailure('offline');
      final parts = await open(tester);
      effects.pickedDate = DateTime(2026, 10, 3);

      await parts.timeline.pickDateToJumpTo();
      await settle(tester);

      final failure = effects.failures.single;
      expect(failure.failure, RoomFailure.jumpToDate);
      expect(failure.error?.details, 'offline');
      expect(parts.timeline.isFocused, isFalse);
    });
  });

  group('unread mentions', () {
    testChatRoomParts('are listed once sync counts some, and each is '
        'skipped once it was jumped to', (tester) async {
      native.responses['room_unread_mentions'] = [r'$m11', r'$m12'];
      final parts = await open(tester);
      expect(parts.timeline.pendingMentionEventIds, isEmpty);

      parts.timeline.onSyncedUnreadMentionCount(2);
      await tester.pump();
      expect(parts.timeline.pendingMentionEventIds, [r'$m11', r'$m12']);

      parts.timeline.jumpToNextUnreadMention();
      await settle(tester);
      expect(parts.timeline.pendingMentionEventIds, [r'$m12']);
      expect(parts.timeline.hasReturnPoints, isFalse);
    });
  });

  group('a new message from someone else', () {
    testChatRoomParts('is cued to the page for its sound, while the room '
        'is what the user sees', (tester) async {
      final parts = await open(tester);
      expect(effects.soundCues, isEmpty);

      live.replaceMessages([...live.messages, _message(13)]);
      await tester.pump();
      expect(effects.soundCues.single.sound, ChatSound.receive);

      parts.timeline.didChangeDependencies(
        isOnTopRoute: false,
        showDeletedMessages: true,
        animateMessageDeletion: true,
      );
      live.replaceMessages([...live.messages, _message(14)]);
      await tester.pump();
      expect(effects.soundCues, hasLength(1));
    });
  });
}
