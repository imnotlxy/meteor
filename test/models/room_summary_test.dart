import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/app_localizations_en.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/message_preview.dart';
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
    'isEncryptionKnown': true,
    'isPinned': false,
    'isLowPriority': false,
    'isDirect': false,
    'isSpace': false,
    'activeMembersCount': 2,
    'joinedMembersCount': 2,
    'lastMessage': null,
    'unreadCount': 0,
    'unreadMentionsCount': 0,
    'isMarkedUnread': isMarkedUnread,
    'isOutdatedVersion': false,
    'showsMediaPreviews': true,
    'canSendMessages': true,
    'directUserId': null,
    'aliases': <String>[],
    'folders': <String>[],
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

  test('decodes how the call of the last message rang', () {
    RoomMessageBrief? lastMessage(String? ringing) => RoomSummary.fromJson({
      ...summaryJson(null),
      'lastMessage': {
        'eventId': r'$call',
        'preview': {'type': 'call', 'isVideo': false},
        'timestampMillis': 1,
        'senderId': '@bob:localhost',
        'senderName': 'Bob',
        'isOwnMessage': false,
        'isSystem': false,
        'isMention': false,
        'isReplacement': false,
        'ringing': ?ringing,
      },
    }).lastMessage;
    expect(lastMessage('ring')?.ringing, IncomingCallKind.ring);
    expect(lastMessage('notification')?.ringing, IncomingCallKind.notification);
    expect(lastMessage(null)?.ringing, isNull);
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
      'showsMediaPreviews': true,
      'canSendMessages': true,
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

  group('names the sender of the last message', () {
    final en = AppLocalizationsEn();
    RoomMessageBrief brief(String senderId, {bool isOwnMessage = false}) =>
        RoomMessageBrief(
          preview: MessagePreview.fromJson({'type': 'text', 'body': 'hi'}),
          timestamp: DateTime(2026),
          senderId: senderId,
          senderName: senderId.substring(1, 6),
          isOwnMessage: isOwnMessage,
        );

    test('but not the partner of a direct chat, who names the room', () {
      final room = RoomSummary(
        id: '!dm:localhost',
        name: 'carol',
        isDirect: true,
        activeMembersCount: 2,
        directUserId: '@carol:localhost',
        lastMessage: brief('@carol:localhost'),
      );
      expect(room.lastMessageSenderLabel(en), isNull);
    });

    test('in a direct chat a third member joined', () {
      final room = RoomSummary(
        id: '!dm:localhost',
        name: 'carol',
        isDirect: true,
        activeMembersCount: 3,
        directUserId: '@carol:localhost',
        lastMessage: brief('@carol:localhost'),
      );
      expect(room.lastMessageSenderLabel(en), 'carol');
    });

    test('in a direct chat with oneself', () {
      final room = RoomSummary(
        id: '!self:localhost',
        name: 'me',
        isDirect: true,
        activeMembersCount: 1,
        directUserId: '@me:localhost',
        lastMessage: brief('@me:localhost', isOwnMessage: true),
      );
      expect(room.lastMessageSenderLabel(en), en.roomTileSenderYou);
    });

    test('in a direct chat when it is the user', () {
      final room = RoomSummary(
        id: '!dm:localhost',
        name: 'carol',
        isDirect: true,
        directUserId: '@carol:localhost',
        lastMessage: brief('@me:localhost', isOwnMessage: true),
      );
      expect(room.lastMessageSenderLabel(en), en.roomTileSenderYou);
    });

    test('in a group', () {
      final room = RoomSummary(
        id: '!group:localhost',
        name: 'Group',
        lastMessage: brief('@carol:localhost'),
      );
      expect(room.lastMessageSenderLabel(en), 'carol');
    });
  });

  group('the latest message under a reaction', () {
    Map<String, Object?> brief(
      String eventId,
      int timestamp,
      Map<String, Object?> preview, {
      Map<String, Object?>? covered,
    }) => {
      'eventId': eventId,
      'preview': preview,
      'timestampMillis': timestamp,
      'senderId': '@bob:localhost',
      'senderName': 'Bob',
      'isOwnMessage': false,
      'isSystem': false,
      'isMention': false,
      'isReplacement': false,
      'covered': ?covered,
    };
    const text = {'type': 'text', 'body': 'hi'};
    const reaction = {'type': 'reaction', 'key': '👍', 'message': text};

    RoomSummary roomWith(Map<String, Object?> lastMessage) => RoomSummary(
      id: '!r:localhost',
      name: 'Room',
      lastMessage: RoomMessageBrief.fromJson(lastMessage),
    );

    test('is the message the reaction covers', () {
      final room = roomWith(
        brief(r'$r', 9, reaction, covered: brief(r'$m', 1, text)),
      );
      expect(room.lastMessage?.eventId, r'$r');
      expect(room.latestMessage?.eventId, r'$m');
      expect(room.latestMessage?.timestamp.millisecondsSinceEpoch, 1);
    });

    test('is none when the reaction covers nothing', () {
      expect(roomWith(brief(r'$r', 9, reaction)).latestMessage, isNull);
    });

    test('is the last message when that is no reaction', () {
      expect(roomWith(brief(r'$m', 1, text)).latestMessage?.eventId, r'$m');
    });
  });
}
