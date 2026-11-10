import 'package:meteor_push/meteor_push.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('PushMessage.fromData', () {
    test('reads the room, event and unread count of a hedwig payload', () {
      final message = PushMessage.fromData({
        'room_id': '!room:localhost',
        'event_id': r'$event',
        'counts': '{"unread":3}',
      });

      expect(message?.roomId, '!room:localhost');
      expect(message?.eventId, r'$event');
      expect(message?.unreadCount, 3);
    });

    test('accepts counts already decoded into a map', () {
      final message = PushMessage.fromData({
        'room_id': '!room:localhost',
        'event_id': r'$event',
        'counts': {'unread': 2},
      });

      expect(message?.unreadCount, 2);
    });

    test('reads the account of a push from Sygnal', () {
      final message = PushMessage.fromData({
        'room_id': '!room:localhost',
        'event_id': r'$event',
        'meteor_account': 'abc',
      });

      expect(message?.accountId, 'abc');
    });

    test('reads the account of a push from hedwig', () {
      final message = PushMessage.fromData({
        'room_id': '!room:localhost',
        'event_id': r'$event',
        'devices':
            '[{"app_id":"a","pushkey":"k","data":{"data_message":"android",'
            '"default_payload":{"meteor_account":"abc"}}}]',
      });

      expect(message?.accountId, 'abc');
    });

    test('a push may name no account', () {
      final payloads = <Map<String, Object?>>[
        {},
        {'devices': 'not json'},
        {'devices': '[]'},
        {'devices': '[{"data":{"data_message":"android"}}]'},
      ];
      for (final payload in payloads) {
        final message = PushMessage.fromData({
          'room_id': '!room:localhost',
          'event_id': r'$event',
          ...payload,
        });

        expect(message, isNotNull);
        expect(message?.accountId, isNull);
      }
    });

    test('ignores badge-only pushes without a room or event', () {
      expect(PushMessage.fromData({'counts': '{"unread":1}'}), isNull);
      expect(PushMessage.fromData({'room_id': '!room:localhost'}), isNull);
    });
  });
}
