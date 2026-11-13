import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';

void main() {
  late List<String> openedRoomIds;
  late NotificationTapRouter taps;

  setUp(() {
    openedRoomIds = [];
    taps = NotificationTapRouter()
      ..onOpen = (target) => openedRoomIds.add(target.roomId);
  });

  test('opens a tap right away while authenticated', () {
    taps
      ..setAuthenticated(true)
      ..open(const NotificationTarget(roomId: '!room:localhost'));

    expect(openedRoomIds, ['!room:localhost']);
  });

  test('holds a launch tap until the launch session is restored', () {
    taps.open(const NotificationTarget(roomId: '!launch:localhost'));
    expect(openedRoomIds, isEmpty);

    taps.setAuthenticated(true);
    taps.setAuthenticated(true);

    expect(openedRoomIds, ['!launch:localhost']);
  });

  test('drops a held tap once the launch session is gone', () {
    taps
      ..open(const NotificationTarget(roomId: '!launch:localhost'))
      ..setAuthenticated(false)
      ..setAuthenticated(true);

    expect(openedRoomIds, isEmpty);
  });

  test('never holds a tap for the account signed in next', () {
    taps
      ..setAuthenticated(true)
      ..setAuthenticated(false)
      ..open(const NotificationTarget(roomId: '!old:localhost'))
      ..setAuthenticated(true);

    expect(openedRoomIds, isEmpty);
  });

  test('opens the newest of several taps held during the restore', () {
    taps
      ..open(const NotificationTarget(roomId: '!local:localhost'))
      ..open(const NotificationTarget(roomId: '!push:localhost'))
      ..setAuthenticated(true);

    expect(openedRoomIds, ['!push:localhost']);
  });

  test('holds a launch tap read while the launch session restores', () {
    taps
      ..openLaunchTap(const NotificationTarget(roomId: '!launch:localhost'))
      ..setAuthenticated(true);

    expect(openedRoomIds, ['!launch:localhost']);
  });

  test('drops a launch tap read after the next account signed in', () {
    taps
      ..setAuthenticated(false)
      ..setAuthenticated(true)
      ..openLaunchTap(const NotificationTarget(roomId: '!launch:localhost'));

    expect(openedRoomIds, isEmpty);
  });

  group('with several accounts', () {
    const other = NotificationTarget(
      accountId: 'other',
      roomId: '!room:localhost',
      eventId: r'$event',
    );
    late String? runningId;
    late List<String> switches;
    late List<NotificationTarget> opened;
    late Future<void> Function(String) onSwitch;
    late NotificationTapRouter router;

    setUp(() {
      runningId = 'mine';
      switches = [];
      opened = [];
      onSwitch = (_) async {};
      router = NotificationTapRouter(
        runningAccountId: () async => runningId,
        switchToAccount: (accountId) {
          switches.add(accountId);
          return onSwitch(accountId);
        },
      )..onOpen = opened.add;
    });

    test('a target of the running account opens without a switch', () async {
      runningId = 'other';
      router
        ..setAuthenticated(true)
        ..open(other);
      await pumpEventQueue();

      expect(switches, isEmpty);
      expect(opened, [other]);
    });

    test('a target of another account opens once that one runs', () async {
      router
        ..setAuthenticated(true)
        ..open(other);
      await pumpEventQueue();

      expect(switches, ['other']);
      expect(opened, isEmpty);

      runningId = 'other';
      router
        ..setAuthenticated(false)
        ..setAuthenticated(true);
      await pumpEventQueue();

      expect(opened, [other]);
    });

    test('a launch tap of another account switches once restored', () async {
      router
        ..open(other)
        ..setAuthenticated(true);
      await pumpEventQueue();

      expect(switches, ['other']);
    });

    test('a switch that brings the old account back opens nothing', () async {
      router
        ..setAuthenticated(true)
        ..open(other);
      await pumpEventQueue();

      router
        ..setAuthenticated(false)
        ..setAuthenticated(true);
      await pumpEventQueue();

      expect(opened, isEmpty);
      expect(switches, ['other']);
    });

    test('a switch refused right away is forgotten', () async {
      onSwitch = (_) async => throw HubException('gone');
      router
        ..setAuthenticated(true)
        ..open(other);
      await pumpEventQueue();

      runningId = 'other';
      router
        ..setAuthenticated(false)
        ..setAuthenticated(true);
      await pumpEventQueue();

      expect(opened, isEmpty);
    });

    test('a target of no particular account opens in the running one', () {
      const unnamed = NotificationTarget(roomId: '!room:localhost');
      router
        ..setAuthenticated(true)
        ..open(unnamed);

      expect(opened, [unnamed]);
      expect(switches, isEmpty);
    });
    group('while accounts switch', () {
      const otherRoom = NotificationTarget(
        accountId: 'other',
        roomId: '!second:localhost',
      );
      const third = NotificationTarget(
        accountId: 'third',
        roomId: '!third:localhost',
      );
      late Completer<void> switched;

      setUp(() {
        switched = Completer<void>();
        onSwitch = (_) => switched.future;
      });

      /// What the hub tells while it switches to [accountId], before its
      /// switch command answers: the old session ends, the new one runs.
      Future<void> bringToFront(String accountId) async {
        router
          ..accountSwitching()
          ..setAuthenticated(false);
        runningId = accountId;
        router.setAuthenticated(true);
        await pumpEventQueue();
      }

      Future<void> startSwitchTo(NotificationTarget target) async {
        router
          ..setAuthenticated(true)
          ..open(target);
        await pumpEventQueue();
        router
          ..accountSwitching()
          ..setAuthenticated(false);
      }

      test(
        'a second tap in the same account opens that room instead',
        () async {
          await startSwitchTo(other);
          router.open(otherRoom);
          runningId = 'other';
          router.setAuthenticated(true);
          await pumpEventQueue();
          expect(opened, isEmpty);

          switched.complete();
          await pumpEventQueue();

          expect(switches, ['other']);
          expect(opened, [otherRoom]);
        },
      );

      test('a second tap of another account switches on to that one', () async {
        await startSwitchTo(other);
        router.open(third);
        runningId = 'other';
        router.setAuthenticated(true);
        await pumpEventQueue();

        final first = switched;
        switched = Completer<void>();
        first.complete();
        await pumpEventQueue();
        expect(switches, ['other', 'third']);
        expect(opened, isEmpty);

        await bringToFront('third');
        switched.complete();
        await pumpEventQueue();

        expect(switches, ['other', 'third']);
        expect(opened, [third]);
      });

      test(
        'a tap during a switch that fails is routed once it failed',
        () async {
          const mine = NotificationTarget(
            accountId: 'mine',
            roomId: '!mine:localhost',
          );
          await startSwitchTo(other);
          router.open(mine);
          // The hub brings the account it left back before the switch answers.
          runningId = 'mine';
          router.setAuthenticated(true);
          await pumpEventQueue();

          switched.completeError(HubException('could not start'));
          await pumpEventQueue();

          expect(switches, ['other']);
          expect(opened, [mine]);
        },
      );

      test('a later tap of the account that failed to start switches no '
          'more', () async {
        await startSwitchTo(other);
        router.open(otherRoom);
        runningId = 'mine';
        router.setAuthenticated(true);
        switched.completeError(HubException('could not start'));
        await pumpEventQueue();

        expect(switches, ['other']);
        expect(opened, isEmpty);
      });

      test('a tap during a switch started elsewhere opens in its account '
          'once that one runs', () async {
        router.setAuthenticated(true);
        router
          ..accountSwitching()
          ..setAuthenticated(false)
          ..open(other);
        runningId = 'other';
        router.setAuthenticated(true);
        await pumpEventQueue();

        expect(switches, isEmpty);
        expect(opened, [other]);
      });

      test('a sign-out during a switch drops what was tapped', () async {
        await startSwitchTo(other);
        router
          ..open(otherRoom)
          ..sessionEnded();
        switched.complete();
        await pumpEventQueue();
        runningId = 'other';
        router.setAuthenticated(true);
        await pumpEventQueue();

        expect(opened, isEmpty);
      });
    });
  });
}
