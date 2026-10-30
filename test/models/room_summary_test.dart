import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';

void main() {
  Map<String, Object?> summaryJson(
    String? draftPreview, {
    String notificationMode = 'allMessages',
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
}
