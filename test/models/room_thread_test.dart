import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_thread.dart';

Map<String, Object?> _preview(String eventId, String body, int millis) => {
  'eventId': eventId,
  'senderId': '@thr:localhost',
  'senderName': 'Thr',
  'senderAvatarUrl': null,
  'preview': {'type': 'text', 'body': body},
  'timestampMillis': millis,
};

void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  test('reply count label is singular for one reply', () {
    expect(
      const ChatThreadSummary(replyCount: 1).replyCountLabel(l10n),
      '1 reply',
    );
    expect(
      const ChatThreadSummary(replyCount: 3).replyCountLabel(l10n),
      '3 replies',
    );
  });

  test('decodes a thread summary on a timeline message', () {
    final message = ChatMessage.fromJson({
      'id': r'$root',
      'eventId': r'$root',
      'isSystem': false,
      'senderId': '@thr:localhost',
      'senderName': 'Thr',
      'body': 'root',
      'timestampMillis': 0,
      'isSticker': false,
      'isMe': false,
      'isHighlighted': false,
      'canDelete': false,
      'canEdit': false,
      'canForward': false,
      'isPinned': false,
      'canPin': false,
      'isEdited': false,
      'isVoiceMessage': false,
      'isUnableToDecrypt': false,
      'isSpoiler': false,
      'reactions': <Object>[],
      'readReceiptUserIds': <Object>[],
      'audioWaveform': <Object>[],
      'threadSummary': {
        'numReplies': 2,
        'latestReply': _preview(r'$reply', 'latest', 1000),
      },
    });

    expect(message.threadSummary?.replyCount, 2);
    expect(
      message.threadSummary?.latestReply?.preview.describe(l10n),
      'latest',
    );
  });

  test('decodes a thread list page and its latest activity', () {
    final page = RoomThreadsPage.fromJson({
      'threads': [
        {
          'root': _preview(r'$root1', 'first', 1000),
          'numReplies': 1,
          'latestReply': _preview(r'$reply1', 'answer', 5000),
        },
        {
          'root': _preview(r'$root2', 'second', 2000),
          'numReplies': 0,
          'latestReply': null,
        },
      ],
      'endReached': true,
    });

    expect(page.endReached, isTrue);
    expect(page.threads.map((thread) => thread.rootEventId), [
      r'$root1',
      r'$root2',
    ]);
    expect(
      page.threads.first.latestActivity,
      DateTime.fromMillisecondsSinceEpoch(5000),
    );
    expect(
      page.threads.last.latestActivity,
      DateTime.fromMillisecondsSinceEpoch(2000),
    );
  });
}
