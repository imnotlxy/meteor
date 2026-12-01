import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/chat_room/room_status.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/builders.dart';
import '../../support/fake_native.dart';

const _roomId = '!room:localhost';

Map<String, Object?> _typing(String roomId, List<String> names) => {
  'roomId': roomId,
  'users': [
    for (final name in names)
      {'userId': '@$name:localhost', 'displayName': name},
  ],
};

/// The status of an open room follows sync without a page around it: it
/// holds no widget, so these tests pump none.
void main() {
  late FakeNative native;
  late List<int> mentionCounts;
  late int notified;

  setUp(() {
    native = FakeNative(
      responses: {...chatRoomResponses},
      rooms: [roomJson(id: _roomId, name: 'Listed')],
    );
    MeteorNative.instanceForTesting = native;
    mentionCounts = [];
    notified = 0;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  ChatRoomStatus open({
    bool isThread = false,
    String name = 'Opened',
    int? joinedMembersCount,
    RoomSuccessor? successor,
  }) {
    final status = ChatRoomStatus(
      account: AccountScope.forTesting,
      roomId: _roomId,
      isThread: isThread,
      opened: (
        name: name,
        joinedMembersCount: joinedMembersCount,
        successor: successor,
        predecessor: null,
      ),
      onUnreadMentionsCount: mentionCounts.add,
    )..addListener(() => notified++);
    addTearDown(status.dispose);
    return status;
  }

  test('the room shows as it was opened until sync tells of it, and tells '
      'the mentions it counts', () async {
    final status = open(joinedMembersCount: 2);
    await pumpEventQueue();
    notified = 0;

    expect(status.roomName, 'Opened');
    expect(status.joinedMembersCount, 2);

    native.emitRoom(
      roomJson(
        id: _roomId,
        name: 'Renamed',
        members: 5,
        unreadMentionsCount: 3,
      ),
    );
    await pumpEventQueue();

    expect(status.roomName, 'Renamed');
    expect(status.joinedMembersCount, 5);
    expect(mentionCounts, [3]);
    expect(notified, 1);
  });

  test('a room that reads the same tells nobody', () async {
    final status = open(name: 'Listed', joinedMembersCount: 3);
    await pumpEventQueue();
    native.emitRoom(roomJson(id: _roomId, name: 'Listed', unreadCount: 1));
    await pumpEventQueue();
    notified = 0;

    native.emitRoom(roomJson(id: _roomId, name: 'Listed', unreadCount: 2));
    await pumpEventQueue();

    expect(status.roomName, 'Listed');
    expect(notified, 0);
  });

  test('a page opened anew with another name shows that name', () async {
    final status = open();
    native.emitRoom(roomJson(id: _roomId, name: 'Synced'));
    await pumpEventQueue();
    expect(status.roomName, 'Synced');

    status.updateOpened((
      name: 'Opened again',
      joinedMembersCount: null,
      successor: null,
      predecessor: null,
    ));

    expect(status.roomName, 'Opened again');
  });

  test('who is typing is asked once and then follows the events of the '
      'room', () async {
    native.responses['typing_users'] = _typing(_roomId, ['ann']);
    final status = open();
    await pumpEventQueue();
    expect(status.typingUsers, ['ann']);

    native.emit('typing_users', _typing('!other:localhost', ['carol']));
    await pumpEventQueue();
    expect(status.typingUsers, ['ann']);

    native.emit('typing_users', _typing(_roomId, ['bob', 'carol']));
    await pumpEventQueue();
    expect(status.typingUsers, ['bob', 'carol']);
  });

  test('an event ahead of the answer is not overwritten by it', () async {
    final answer = native.gates['typing_users'] = Completer<void>();
    native.responses['typing_users'] = _typing(_roomId, ['stale']);
    final status = open();

    native.emit('typing_users', _typing(_roomId, ['bob']));
    await pumpEventQueue();
    answer.complete();
    await pumpEventQueue();

    expect(status.typingUsers, ['bob']);
  });

  test('a thread shows nobody typing', () async {
    native.responses['typing_users'] = _typing(_roomId, ['ann']);
    final status = open(isThread: true);
    await pumpEventQueue();
    native.emit('typing_users', _typing(_roomId, ['bob']));
    await pumpEventQueue();

    expect(status.typingUsers, isEmpty);
    expect(native.commandNames, isNot(contains('typing_users')));
  });

  test('a room replaced or left is closed to sending', () async {
    final replaced = open(successor: const RoomSuccessor(roomId: '!new:x'));
    await pumpEventQueue();
    expect(replaced.isClosedToSending, isTrue);
    expect(replaced.lostMembership, isNull);

    final status = open();
    await pumpEventQueue();
    expect(status.isClosedToSending, isFalse);
    expect(status.allowsTakingPart, isTrue);

    native.emit('own_membership_changed', {
      'roomId': _roomId,
      'membership': SpaceRoomMembership.left.name,
    });
    await pumpEventQueue();

    expect(status.lostMembership, SpaceRoomMembership.left);
    expect(status.isClosedToSending, isTrue);
    expect(status.allowsTakingPart, isFalse);
  });

  test('an incomplete key download shows until it completes or is '
      'dismissed', () async {
    final status = open();
    await pumpEventQueue();

    native.emit('room_key_download', {
      'roomId': '!other:localhost',
      'status': 'backupUnavailable',
    });
    await pumpEventQueue();
    expect(status.keyDownload, isNull);

    native.emit('room_key_download', {
      'roomId': _roomId,
      'status': 'backupUnavailable',
    });
    await pumpEventQueue();
    expect(status.keyDownload!.status, RoomKeyDownloadStatus.backupUnavailable);

    status.dismissKeyDownload();
    expect(status.keyDownload, isNull);

    native.emit('room_key_download', {
      'roomId': _roomId,
      'status': 'keysNotInBackup',
    });
    await pumpEventQueue();
    native.emit('room_key_download', {'roomId': _roomId, 'status': 'complete'});
    await pumpEventQueue();
    expect(status.keyDownload, isNull);
  });

  test('a retry that fails shows as a failed download', () async {
    final status = open();
    await pumpEventQueue();
    final answer = native.gates['retry_room_decryption'] = Completer<void>();
    native.responses['retry_room_decryption'] = commandFailure(
      'offline',
      'network',
    );

    final retry = status.retryDecryption();
    expect(status.isRetryingDecryption, isTrue);
    answer.complete();
    await retry;

    expect(status.isRetryingDecryption, isFalse);
    expect(status.keyDownload!.status, RoomKeyDownloadStatus.failed);
    expect(status.keyDownload!.errorCode, HubErrorCode.network);
    expect(status.keyDownload!.details, 'offline');
  });

  test('encryption is as the room list has it, and the homeserver is asked '
      'only while nobody knows', () async {
    final status = open();
    await pumpEventQueue();
    expect(status.isEncrypted, isFalse);
    status.learnEncryption();
    await pumpEventQueue();
    expect(native.commandNames, isNot(contains('room_encryption')));

    native.emitRoom(
      roomJson(id: _roomId, name: 'Listed', isEncryptionKnown: false),
    );
    await pumpEventQueue();
    expect(status.isEncrypted, isNull);
    native.responses['room_encryption'] = true;

    status.learnEncryption();
    status.learnEncryption();
    await pumpEventQueue();

    expect(native.argsOf('room_encryption'), hasLength(1));
    expect(status.isEncrypted, isTrue);
  });

  for (final (change, room, isEncrypted) in [
    (
      'turns encrypted',
      roomJson(id: _roomId, name: 'Listed', isEncrypted: true),
      true,
    ),
    (
      'is no longer known to be encrypted or not',
      roomJson(id: _roomId, name: 'Listed', isEncryptionKnown: false),
      null,
    ),
  ]) {
    test('a room that $change with the first thing sync tells of it, and '
        'reads the same otherwise, tells so', () async {
      final status = open(name: 'Listed', joinedMembersCount: 3);
      await pumpEventQueue();
      expect(status.isEncrypted, isFalse);
      notified = 0;

      native.emitRoom(room);
      await pumpEventQueue();

      expect(status.isEncrypted, isEncrypted);
      expect(notified, 1);
    });
  }

  test('encryption stays as it was when the page opened until sync tells of '
      'the room, whatever the room list says by then', () async {
    final status = open(name: 'Listed', joinedMembersCount: 3);
    await pumpEventQueue();

    native.setRooms([roomJson(id: _roomId, name: 'Listed', isEncrypted: true)]);

    expect(status.isEncrypted, isFalse);
  });

  test('how the room notifies is as sync last told', () async {
    final status = open();
    await pumpEventQueue();
    expect(status.notificationMode, RoomNotificationMode.allMessages);

    native.emitRoom(
      roomJson(id: _roomId, name: 'Listed', notificationMode: 'mentionsOnly'),
    );
    await pumpEventQueue();

    expect(status.notificationMode, RoomNotificationMode.mentionsOnly);
  });

  test('an answer that comes once the page is gone tells nobody', () async {
    final answer = native.gates['retry_room_decryption'] = Completer<void>();
    final status = ChatRoomStatus(
      account: AccountScope.forTesting,
      roomId: _roomId,
      isThread: false,
      opened: (
        name: 'Opened',
        joinedMembersCount: null,
        successor: null,
        predecessor: null,
      ),
      onUnreadMentionsCount: mentionCounts.add,
    );
    await pumpEventQueue();
    final retry = status.retryDecryption();
    status.addListener(() => notified++);

    status.dispose();
    answer.complete();
    await retry;
    native.emitRoom(roomJson(id: _roomId, name: 'Renamed'));
    await pumpEventQueue();

    expect(notified, 0);
    expect(mentionCounts, isEmpty);
  });
}
