import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/notification_tap_router.dart';

void main() {
  late List<String> openedRoomIds;
  late NotificationTapRouter taps;

  setUp(() {
    openedRoomIds = [];
    taps = NotificationTapRouter()..onOpenRoom = openedRoomIds.add;
  });

  test('opens a tap right away while authenticated', () {
    taps
      ..setAuthenticated(true)
      ..open('!room:localhost');

    expect(openedRoomIds, ['!room:localhost']);
  });

  test('holds a launch tap until the launch session is restored', () {
    taps.open('!launch:localhost');
    expect(openedRoomIds, isEmpty);

    taps.setAuthenticated(true);
    taps.setAuthenticated(true);

    expect(openedRoomIds, ['!launch:localhost']);
  });

  test('drops a held tap once the launch session is gone', () {
    taps
      ..open('!launch:localhost')
      ..setAuthenticated(false)
      ..setAuthenticated(true);

    expect(openedRoomIds, isEmpty);
  });

  test('never holds a tap for the account signed in next', () {
    taps
      ..setAuthenticated(true)
      ..setAuthenticated(false)
      ..open('!old:localhost')
      ..setAuthenticated(true);

    expect(openedRoomIds, isEmpty);
  });

  test('opens the newest of several taps held during the restore', () {
    taps
      ..open('!local:localhost')
      ..open('!push:localhost')
      ..setAuthenticated(true);

    expect(openedRoomIds, ['!push:localhost']);
  });

  test('holds a launch tap read while the launch session restores', () {
    taps
      ..openLaunchTap('!launch:localhost')
      ..setAuthenticated(true);

    expect(openedRoomIds, ['!launch:localhost']);
  });

  test('drops a launch tap read after the next account signed in', () {
    taps
      ..setAuthenticated(false)
      ..setAuthenticated(true)
      ..openLaunchTap('!launch:localhost');

    expect(openedRoomIds, isEmpty);
  });
}
