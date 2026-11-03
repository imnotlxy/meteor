import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/pinned_messages.dart';

Map<String, Object?> _messageJson(String eventId, String body) => {
  'id': 'id-$eventId',
  'eventId': eventId,
  'isSystem': false,
  'senderId': '@alice:localhost',
  'senderName': 'Alice',
  'body': body,
  'timestampMillis': 0,
  'isSticker': false,
  'isMe': false,
  'isHighlighted': false,
  'canDelete': false,
  'canEdit': false,
  'canForward': false,
  'isPinned': true,
  'canPin': true,
  'isEdited': false,
  'isVoiceMessage': false,
  'isUnableToDecrypt': false,
  'isSpoiler': false,
  'reactions': <Object>[],
  'readReceiptUserIds': <Object>[],
  'audioWaveform': <Object>[],
};

void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  final pinned = PinnedMessages.fromJson({
    'roomId': '!room:localhost',
    'canPin': true,
    'isLoading': false,
    'messages': [
      {
        'eventId': r'$old',
        'message': _messageJson(r'$old', 'first pin'),
        'isRedacted': false,
      },
      {'eventId': r'$gone', 'message': null, 'isRedacted': true},
      {'eventId': r'$missing', 'message': null, 'isRedacted': false},
    ],
  });

  test('decodes pins with their messages and pin flags', () {
    expect(pinned.roomId, '!room:localhost');
    expect(pinned.canPin, isTrue);
    expect(pinned.messages.first.message?.body, 'first pin');
    expect(pinned.messages.first.message?.isPinned, isTrue);
    expect(pinned.messages.first.message?.canPin, isTrue);
    expect(pinned.messages[1].isRedacted, isTrue);
  });

  test('lists the most recent pin first', () {
    expect(pinned.newestFirst.map((pin) => pin.eventId), [
      r'$missing',
      r'$gone',
      r'$old',
    ]);
  });

  test('previews redacted, unavailable and loading pins', () {
    expect(pinned.previewTextOf(pinned.messages[0], l10n), 'first pin');
    expect(pinned.previewTextOf(pinned.messages[1], l10n), 'Message deleted');
    expect(
      pinned.previewTextOf(pinned.messages[2], l10n),
      'Message unavailable',
    );

    final loading = PinnedMessages(
      roomId: pinned.roomId,
      canPin: false,
      isLoading: true,
      messages: pinned.messages,
    );
    expect(loading.previewTextOf(pinned.messages[2], l10n), 'Loading message…');
  });
}
