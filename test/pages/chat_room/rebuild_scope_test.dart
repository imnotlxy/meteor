import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_header.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/timeline/jump_buttons.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/app_harness.dart';
import '../../support/builders.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/rebuild_counter.dart';

const _roomId = '!room:example.org';

Map<String, Object?> _memberJson(String userId, String name) => {
  'userId': userId,
  'displayName': name,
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

List<ChatMessage> _messages(int count) => [
  for (var index = 0; index < count; index++)
    chatMessage(
      id: 'm$index',
      eventId: '\$m$index',
      senderId: '@me:localhost',
      senderName: 'me',
      body: 'message $index',
      timestamp: DateTime(2026, 10, 30, 9, index),
      isMe: true,
      readReceipts: index == 0
          ? const [ChatReadReceipt(userId: '@ann:localhost')]
          : const [],
    ),
];

/// Counts which parts of the chat page are built again by what changes
/// most often while it is open.
void main() {
  late FakeNative native;
  setUp(
    () => MeteorNative.instanceForTesting = native = FakeNative(
      responses: {
        ...chatRoomResponses,
        'room_members': {
          'members': [_memberJson('@ann:localhost', 'Ann')],
          'canChangePowerLevels': false,
          'maxGrantablePowerLevel': 0,
          'defaultPowerLevel': 0,
          'canNotifyRoom': false,
        },
      },
    ),
  );
  tearDown(() => MeteorNative.instanceForTesting = null);

  /// How often the page, its header, its message list, the button to its
  /// end and its compose bar were built again.
  List<int> counts(RebuildCounter rebuilds) {
    final counts = [
      rebuilds.of<ChatRoomPage>(),
      rebuilds.of<ChatHeader>(),
      rebuilds.of<MessageList>(),
      rebuilds.of<JumpToBottomButton>(),
      rebuilds.of<ComposeBar>(),
    ];
    rebuilds.reset();
    return counts;
  }

  const page = 0, header = 1, list = 2, composeBar = 4;

  testWidgets('a snapshot of the timeline, someone typing and the members '
      'loading build the messages again, not the page around them', (
    tester,
  ) async {
    final rebuilds = RebuildCounter();
    final members = native.gates['room_members'] = Completer<void>();
    final timeline = FakeTimeline(messages: _messages(3));
    await pumpChatRoom(
      tester,
      roomId: _roomId,
      timeline: timeline,
      viewSize: const Size(600, 900),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('message 2', findRichText: true), findsOne);
    rebuilds.reset();

    timeline.replaceMessages(_messages(4));
    await tester.pumpAndSettle();
    expect(find.textContaining('message 3', findRichText: true), findsOne);
    expect(counts(rebuilds), [0, 0, 1, 0, 0], reason: 'after a snapshot');

    native.emit('typing_users', {
      'roomId': _roomId,
      'users': [
        {'userId': '@ann:localhost', 'displayName': 'Ann'},
      ],
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.textContaining('Ann'), findsOne);
    expect(counts(rebuilds), [0, 0, 1, 0, 0], reason: 'after typing');
    await tester.pump(const Duration(seconds: 1));
    rebuilds.reset();

    members.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(counts(rebuilds), [0, 0, 1, 0, 0], reason: 'after the members');
  });

  testWidgets('the room renamed builds the header again, and what is typed '
      'the compose bar', (tester) async {
    final rebuilds = RebuildCounter();
    native.setRooms([roomJson(id: _roomId, name: 'Room')]);
    await pumpChatRoom(
      tester,
      roomId: _roomId,
      timeline: FakeTimeline(messages: _messages(3)),
      viewSize: const Size(600, 900),
    );
    await tester.pumpAndSettle();
    native.emitRoom(roomJson(id: _roomId, name: 'Room', unreadCount: 1));
    await tester.pumpAndSettle();
    rebuilds.reset();

    native.emitRoom(roomJson(id: _roomId, name: 'Renamed'));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ChatHeader, 'Renamed'), findsOne);
    expect(counts(rebuilds), [0, 1, 0, 0, 0]);

    await tester.enterText(find.byType(TextField), '/sh');
    await tester.pumpAndSettle();

    expect(find.text('/shrug'), findsOne);
    final afterTyping = counts(rebuilds);
    expect(afterTyping[page], 0);
    expect(afterTyping[header], 0);
    expect(afterTyping[list], 0);
    expect(afterTyping[composeBar], greaterThan(0));
  });

  testWidgets('selecting another message builds the header that counts '
      'them again, not the page or the compose bar', (tester) async {
    final rebuilds = RebuildCounter();
    await pumpChatRoom(
      tester,
      roomId: _roomId,
      timeline: FakeTimeline(messages: _messages(3)),
      viewSize: const Size(600, 900),
    );
    await tester.pumpAndSettle();

    await tester.longPress(
      find.textContaining('message 2', findRichText: true),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select'));
    await tester.pumpAndSettle();

    expect(find.text('1 selected'), findsOne);
    rebuilds.reset();

    await tester.tap(find.textContaining('message 1', findRichText: true));
    await tester.pumpAndSettle();

    expect(find.text('2 selected'), findsOne);
    expect(rebuilds.of<ChatRoomPage>(), 0);
    expect(rebuilds.of<ComposeBar>(), 0);
  });
}
