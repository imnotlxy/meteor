import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/room_members.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/builders.dart';
import '../../support/fake_native.dart';

const _roomId = '!room:localhost';

Map<String, Object?> _member(String name) => {
  'userId': '@${name.toLowerCase()}:localhost',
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

Map<String, Object?> _members(
  List<String> names, {
  bool canNotifyRoom = false,
}) => {
  'members': [for (final name in names) _member(name)],
  'canChangePowerLevels': false,
  'maxGrantablePowerLevel': 0,
  'defaultPowerLevel': 0,
  'canNotifyRoom': canNotifyRoom,
};

ChatMessage _own(String id, {List<ChatReadReceipt> readBy = const []}) =>
    chatMessage(
      id: id,
      eventId: '\$$id',
      senderId: '@me:localhost',
      isMe: true,
      readReceipts: readBy,
    );

/// The members of an open room load and reload without a page around them:
/// they hold no widget, so these tests pump none.
void main() {
  late FakeNative native;
  late bool isMentionListOpen;
  late int loaded;
  late int notified;

  setUp(() {
    native = FakeNative(
      responses: {
        'room_members': _members(['Ann', 'Bob']),
      },
    );
    MeteorNative.instanceForTesting = native;
    isMentionListOpen = false;
    loaded = 0;
    notified = 0;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  ChatRoomMembers open() {
    final members = ChatRoomMembers(
      account: AccountScope.forTesting,
      roomId: _roomId,
      isMentionListOpen: () => isMentionListOpen,
      onLoaded: () => loaded++,
    )..addListener(() => notified++);
    addTearDown(members.dispose);
    return members;
  }

  int requests() => native.argsOf('room_members').length;

  test('the members load once messages show read receipts to name, and '
      'only once', () async {
    final members = open();

    members.requestForReadReceipts([_own('m1')]);
    expect(requests(), 0);

    final read = [
      _own('m1', readBy: const [ChatReadReceipt(userId: '@ann:localhost')]),
    ];
    members.requestForReadReceipts(read);
    members.requestForReadReceipts(read);
    await pumpEventQueue();

    expect(requests(), 1);
    expect(members.isLoaded, isTrue);
    expect(
      [for (final member in members.members) member.displayName],
      ['Ann', 'Bob'],
    );
    expect(notified, 1);
    expect(loaded, 1);

    members.requestForReadReceipts(read);
    await members.request();
    expect(requests(), 1);
  });

  test('a load that failed is tried again by the next request', () async {
    final members = open();
    native.responses['room_members'] = commandFailure('offline');

    await members.request();
    expect(members.isLoaded, isFalse);
    expect(notified, 0);

    native.responses['room_members'] = _members(['Ann'], canNotifyRoom: true);
    await members.request();

    expect(members.isLoaded, isTrue);
    expect(members.canNotifyRoom, isTrue);
    expect(requests(), 2);
  });

  test('a change of the room\'s state has the next request load the '
      'members again', () async {
    final members = open();
    await members.request();

    native.emit('room_details_changed', '!other:localhost');
    await pumpEventQueue();
    await members.request();
    expect(requests(), 1);

    native.emit('room_details_changed', _roomId);
    await pumpEventQueue();
    expect(requests(), 1, reason: 'nothing shows the members right now');
    native.responses['room_members'] = _members(['Ann', 'Bob', 'Carol']);
    await members.request();

    expect(requests(), 2);
    expect(members.members, hasLength(3));
  });

  test('an open list of mentions follows a change of state at once, also '
      'one that comes while the members load', () async {
    final members = open();
    await members.request();
    isMentionListOpen = true;
    final answer = native.gates['room_members'] = Completer<void>();

    native.emit('room_details_changed', _roomId);
    await pumpEventQueue();
    expect(requests(), 2);

    native.emit('room_details_changed', _roomId);
    await pumpEventQueue();
    expect(requests(), 2, reason: 'one load at a time');
    answer.complete();
    await pumpEventQueue();

    expect(requests(), 3);
    expect(loaded, 3);
  });

  test('read receipts are named by the members, under the latest own '
      'message each reader got to, and put together once per change', () async {
    final members = open();
    final messages = [
      _own(
        'm1',
        readBy: [
          ChatReadReceipt(
            userId: '@bob:localhost',
            timestamp: DateTime(2026, 11, 30, 9),
          ),
        ],
      ),
      chatMessage(
        id: 'theirs',
        eventId: r'$theirs',
        readReceipts: const [ChatReadReceipt(userId: '@ann:localhost')],
      ),
      _own('m2', readBy: const [ChatReadReceipt(userId: '@zed:localhost')]),
    ];

    final before = members.readReceiptsByMessageId(
      messages,
      messageRevision: 1,
      joinedMembersCount: 3,
    );
    expect(before.keys, ['m1', 'm2']);
    expect(
      [for (final reader in before['m1']!) reader.displayName],
      ['@ann:localhost', '@bob:localhost'],
    );
    expect(before['m1']!.first.readAt, isNull);
    expect(
      identical(
        members.readReceiptsByMessageId(
          messages,
          messageRevision: 1,
          joinedMembersCount: 3,
        ),
        before,
      ),
      isTrue,
    );

    await members.request();
    final named = members.readReceiptsByMessageId(
      messages,
      messageRevision: 1,
      joinedMembersCount: 3,
    );

    expect(
      [for (final reader in named['m1']!) reader.displayName],
      ['Ann', 'Bob'],
    );
    expect(named['m2']!.single.displayName, '@zed:localhost');

    final oneToOne = members.readReceiptsByMessageId(
      messages,
      messageRevision: 1,
      joinedMembersCount: 2,
    );
    expect(oneToOne['m1']!.last.isSoleOtherMember, isTrue);
    expect(oneToOne['m1']!.last.readAt, DateTime(2026, 11, 30, 9));
  });

  test('members that come once the page is gone tell nobody', () async {
    final answer = native.gates['room_members'] = Completer<void>();
    final members = ChatRoomMembers(
      account: AccountScope.forTesting,
      roomId: _roomId,
      isMentionListOpen: () => isMentionListOpen,
      onLoaded: () => loaded++,
    )..addListener(() => notified++);
    final request = members.request();

    members.dispose();
    answer.complete();
    await request;

    expect(notified, 0);
    expect(loaded, 0);
    expect(members.isLoaded, isFalse);
  });
}
