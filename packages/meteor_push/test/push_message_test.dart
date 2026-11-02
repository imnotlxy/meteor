import 'package:meteor_push/meteor_push.dart';
import 'package:test/test.dart';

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

    test('ignores badge-only pushes without a room or event', () {
      expect(PushMessage.fromData({'counts': '{"unread":1}'}), isNull);
      expect(PushMessage.fromData({'room_id': '!room:localhost'}), isNull);
    });
  });
}
