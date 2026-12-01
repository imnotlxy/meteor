import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/builders.dart';
import '../../support/chat_room_parts.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

ChatMessage _message(int index, {bool isMe = false, bool canEdit = false}) =>
    chatMessage(
      id: 'm$index',
      eventId: '\$m$index',
      senderName: 'Sender $index',
      body: 'message $index',
      isMe: isMe,
      canEdit: canEdit,
      timestamp: DateTime(2026, 11, 20, 10, index),
    );

/// The keys that reach into the timeline from the composer run with no page
/// around them. The moves need the composer's field to be there to take the
/// focus, so those tests put up that one field and nothing else of the page.
void main() {
  late FakeNative native;
  late FakeChatRoomEffects effects;

  setUp(() {
    native = FakeNative(responses: chatRoomResponses);
    MeteorNative.instanceForTesting = native;
    effects = FakeChatRoomEffects();
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<ChatRoomParts> open(
    WidgetTester tester,
    FakeTimeline live, {
    bool withComposerField = true,
  }) async {
    final parts = openChatRoomParts(effects: effects, live: live);
    await tester.pump();
    if (withComposerField) {
      await tester.pumpWidget(
        Focus(
          focusNode: parts.composer.inputFocusNode,
          child: const SizedBox(),
        ),
      );
    }
    return parts;
  }

  testChatRoomParts(
    'the up arrow edits the newest message of the user\'s own that '
    'can still be edited',
    (tester) async {
      final parts = await open(
        tester,
        FakeTimeline(
          messages: [
            _message(0, isMe: true, canEdit: true),
            _message(1, isMe: true, canEdit: true),
            _message(2),
            _message(3, isMe: true),
          ],
        ),
        withComposerField: false,
      );

      expect(parts.messageKeys.editLastOwnMessage(), isTrue);
      await tester.pump();

      expect(parts.composer.editingMessage?.id, 'm1');
      expect(parts.composer.textController.text, 'message 1');
    },
  );

  testChatRoomParts('the up arrow leaves a composer that is replying alone', (
    tester,
  ) async {
    final parts = await open(
      tester,
      FakeTimeline(messages: [_message(0, isMe: true, canEdit: true)]),
      withComposerField: false,
    );
    parts.composer.replyTo(_message(0, isMe: true, canEdit: true));

    expect(parts.messageKeys.editLastOwnMessage(), isFalse);
    expect(parts.composer.editingMessage, isNull);
  });

  testChatRoomParts(
    'nothing moves the reply while the composer cannot take the '
    'focus',
    (tester) async {
      final parts = await open(
        tester,
        FakeTimeline(messages: [_message(0), _message(1)]),
        withComposerField: false,
      );

      expect(parts.messageKeys.canMoveReplyTarget, isFalse);
      parts.messageKeys.moveReplyTarget(older: true);

      expect(parts.composer.replyingToMessage, isNull);
      expect(effects.announcedReplyTargets, isEmpty);
    },
  );

  testChatRoomParts('moving up replies to the newest message, then to the ones '
      'before it, and tells of each', (tester) async {
    final parts = await open(
      tester,
      FakeTimeline(messages: [_message(0), _message(1), _message(2)]),
    );

    parts.messageKeys.moveReplyTarget(older: true);
    expect(parts.composer.replyingToMessage?.id, 'm2');
    parts.messageKeys.moveReplyTarget(older: true);
    expect(parts.composer.replyingToMessage?.id, 'm1');
    await tester.pump();

    expect(
      [for (final message in effects.announcedReplyTargets) message.id],
      ['m2', 'm1'],
    );
  });

  testChatRoomParts('moving down past the newest message drops the reply', (
    tester,
  ) async {
    final parts = await open(
      tester,
      FakeTimeline(messages: [_message(0), _message(1)]),
    );
    parts.messageKeys
      ..moveReplyTarget(older: true)
      ..moveReplyTarget(older: true);
    expect(parts.composer.replyingToMessage?.id, 'm0');

    parts.messageKeys.moveReplyTarget(older: false);
    expect(parts.composer.replyingToMessage?.id, 'm1');
    parts.messageKeys.moveReplyTarget(older: false);

    expect(parts.composer.replyingToMessage, isNull);
  });

  testChatRoomParts('moving up past the oldest loaded message loads older ones '
      'and goes on to them once they are there', (tester) async {
    final live = FakeTimeline(
      messages: [_message(5), _message(6)],
      onLoadPrevious: (_) async => false,
    );
    final parts = await open(tester, live);
    parts.messageKeys
      ..moveReplyTarget(older: true)
      ..moveReplyTarget(older: true);
    expect(parts.composer.replyingToMessage?.id, 'm5');
    final loadsBefore = live.loadPreviousCalls;

    parts.messageKeys.moveReplyTarget(older: true);
    await tester.pump();
    expect(live.loadPreviousCalls, greaterThan(loadsBefore));
    expect(parts.composer.replyingToMessage?.id, 'm5');

    live.replaceMessages([_message(3), _message(4), _message(5), _message(6)]);
    await tester.pump();
    await tester.pump();

    expect(parts.composer.replyingToMessage?.id, 'm4');
    expect(effects.announcedReplyTargets.last.id, 'm4');
  });

  testChatRoomParts('a move that waits for older messages is dropped with the '
      'parts', (tester) async {
    final live = FakeTimeline(
      messages: [_message(5)],
      onLoadPrevious: (_) async => false,
    );
    final parts = openChatRoomParts(
      effects: effects,
      live: live,
      disposesAtEnd: false,
    );
    await tester.pump();
    await tester.pumpWidget(
      Focus(focusNode: parts.composer.inputFocusNode, child: const SizedBox()),
    );
    parts.messageKeys
      ..moveReplyTarget(older: true)
      ..moveReplyTarget(older: true);
    await tester.pumpWidget(const SizedBox());
    live.replaceMessages([_message(4), _message(5)]);
    await tester.idle();

    parts.dispose(keepTimelineOpen: false);
    await tester.pump();

    expect(effects.announcedReplyTargets.map((message) => message.id), ['m5']);
  });
}
