import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';

void main() {
  Map<String, Object?> summaryJson(
    String? draftPreview, {
    String notificationMode = 'allMessages',
    bool isMarkedUnread = false,
  }) => {
    'id': '!r:localhost',
    'name': 'Room',
    'avatarUrl': null,
    'isInvited': false,
    'isEncrypted': false,
    'isPinned': false,
    'isDirect': false,
    'isSpace': false,
    'activeMembersCount': 2,
    'lastMessage': null,
    'unreadCount': 0,
    'unreadMentionsCount': 0,
    'isMarkedUnread': isMarkedUnread,
    'isOutdatedVersion': false,
    'directUserId': null,
    'aliases': <String>[],
    'heroNames': <String>[],
    'draftPreview': draftPreview,
    'notificationMode': notificationMode,
  };

  test('decodes the main timeline draft preview', () {
    expect(RoomSummary.fromJson(summaryJson('hi')).draftPreview, 'hi');
    expect(RoomSummary.fromJson(summaryJson(null)).draftPreview, isNull);
  });

  test('decodes the room notification mode', () {
    expect(
      RoomSummary.fromJson(summaryJson(null, notificationMode: 'mentionsOnly'))
          .notificationMode,
      RoomNotificationMode.mentionsOnly,
    );
    expect(
      RoomSummary.fromJson(summaryJson(null, notificationMode: 'mute'))
          .notificationMode,
      RoomNotificationMode.mute,
    );
  });

  test('keeps the notification mode through copyWith', () {
    final muted = RoomSummary.fromJson(
      summaryJson(null, notificationMode: 'mute'),
    );
    expect(
      muted.copyWith(isPinned: true).notificationMode,
      RoomNotificationMode.mute,
    );
  });

  test('decodes the unread mark apart from the unread counts', () {
    final marked = RoomSummary.fromJson(
      summaryJson(null, isMarkedUnread: true),
    );
    expect(marked.isMarkedUnread, isTrue);
    expect(marked.unreadCount, 0);
    expect(marked.isUnread, isTrue);
    expect(RoomSummary.fromJson(summaryJson(null)).isUnread, isFalse);
  });

  test('keeps the unread mark through copyWith', () {
    const marked = RoomSummary(id: '!r', name: 'Room', isMarkedUnread: true);
    expect(marked.copyWith(isPinned: true).isMarkedUnread, isTrue);
    expect(marked.copyWith(isMarkedUnread: false).isUnread, isFalse);
  });

  test('decodes who sent a pending invite', () {
    final invite = RoomSummary.fromJson({
      ...summaryJson(null),
      'isInvited': true,
      'inviter': {'userId': '@spam:localhost', 'displayName': 'Spammer'},
    });
    expect(invite.inviter?.userId, '@spam:localhost');
    expect(invite.inviter?.displayName, 'Spammer');
    expect(RoomSummary.fromJson(summaryJson(null)).inviter, isNull);
  });

  test('decodes the links to the versions of an upgraded room', () {
    final room = RoomSummary.fromJson({
      ...summaryJson(null),
      'successor': {'roomId': '!new:localhost'},
      'predecessor': {
        'roomId': '!older:localhost',
        'via': ['example.org'],
      },
      'isOutdatedVersion': true,
    });
    expect(room.successor, const RoomSuccessor(roomId: '!new:localhost'));
    expect(
      room.predecessor,
      const RoomPredecessor(roomId: '!older:localhost', via: ['example.org']),
    );
    expect(room.isOutdatedVersion, isTrue);

    final plain = RoomSummary.fromJson(summaryJson(null));
    expect(plain.successor, isNull);
    expect(plain.predecessor, isNull);
    expect(plain.isOutdatedVersion, isFalse);
  });
}
