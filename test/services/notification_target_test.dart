import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/notification_target.dart';

void main() {
  test('survives the payload whole', () {
    const target = NotificationTarget(
      accountId: 'account',
      roomId: '!room:localhost',
      eventId: r'$event',
    );

    expect(NotificationTarget.decode(target.encode()), target);
  });

  test('keeps when its message arrived', () {
    final target = NotificationTarget(
      roomId: '!room:localhost',
      eventId: r'$event',
      timestamp: DateTime.fromMillisecondsSinceEpoch(5),
    );

    expect(NotificationTarget.decode(target.encode()), target);
  });

  test('without a message is covered by any read room', () {
    const target = NotificationTarget(roomId: '!room:localhost');

    expect(target.isCoveredBy(const ReadRoom()), isTrue);
  });

  test(
    'of a message unknown to a room with no time to go by is not covered',
    () {
      const target = NotificationTarget(
        roomId: '!room:localhost',
        eventId: r'$event',
      );

      expect(target.isCoveredBy(const ReadRoom()), isFalse);
    },
  );

  test('leaves out what it does not know', () {
    const target = NotificationTarget(roomId: '!room:localhost');

    expect(target.encode(), '{"roomId":"!room:localhost"}');
    expect(NotificationTarget.decode(target.encode()), target);
  });

  test('reads the bare room ID of an earlier version', () {
    expect(
      NotificationTarget.decode('!room:localhost'),
      const NotificationTarget(roomId: '!room:localhost'),
    );
  });

  test('has no target without a payload or with a broken one', () {
    expect(NotificationTarget.decode(null), isNull);
    expect(NotificationTarget.decode(''), isNull);
    expect(NotificationTarget.decode('{"roomId"'), isNull);
    expect(NotificationTarget.decode('{"accountId":"a"}'), isNull);
  });
}
