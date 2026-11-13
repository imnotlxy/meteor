import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/services/app_lock/app_lock_store.dart';

import '../../support/fake_app_lock.dart';

const _pin = '2580';
const _wrongPin = '1111';

void main() {
  late String dataDir;
  late FakeAppLockSystem system;
  late Duration? now;

  setUp(() {
    dataDir = createAppLockDir();
    system = FakeAppLockSystem();
    now = const Duration(hours: 5);
  });

  AppLockController create() =>
      createAppLock(dataDir, system: system, clock: () => now);

  /// What the next start of the app finds.
  Future<AppLockController> restart() async {
    final controller = create();
    await controller.load();
    return controller;
  }

  Future<AppLockController> lockedWithPin() async {
    await create().setPin(_pin);
    return restart();
  }

  void leaveFor(AppLockController controller, Duration away) {
    controller
      ..handleLifecycle(AppLifecycleState.inactive)
      ..handleLifecycle(AppLifecycleState.hidden)
      ..handleLifecycle(AppLifecycleState.paused);
    now = now! + away;
    controller
      ..handleLifecycle(AppLifecycleState.hidden)
      ..handleLifecycle(AppLifecycleState.inactive)
      ..handleLifecycle(AppLifecycleState.resumed);
  }

  group('turning the lock on and off', () {
    test('an app without a lock starts open', () async {
      final controller = await restart();

      expect(controller.isEnabled, isFalse);
      expect(controller.isLocked, isFalse);
      expect(system.hiddenFromSwitcher, isEmpty);
    });

    test('setting a PIN turns the lock on without locking', () async {
      final controller = create();
      var notified = 0;
      controller.addListener(() => notified++);

      await controller.setPin(_pin);

      expect(controller.isEnabled, isTrue);
      expect(controller.isLocked, isFalse);
      expect(notified, greaterThan(0));
      expect(system.hiddenFromSwitcher, [true]);
    });

    test('an app with a lock starts locked and hidden', () async {
      final controller = await lockedWithPin();

      expect(controller.isEnabled, isTrue);
      expect(controller.isLocked, isTrue);
      expect(system.hiddenFromSwitcher.last, isTrue);
    });

    test('turning the lock off removes it for the next start', () async {
      final controller = create();
      await controller.setPin(_pin);
      await controller.disable();

      expect(controller.isEnabled, isFalse);
      expect(system.hiddenFromSwitcher.last, isFalse);
      expect((await restart()).isLocked, isFalse);
    });

    test('a new PIN replaces the old and keeps biometrics on', () async {
      system.kind = BiometricKind.biometrics;
      final controller = create();
      await controller.setPin(_pin);
      await controller.setBiometricsEnabled(true, reason: '', cancelLabel: '');
      await controller.setPin('9731');

      final next = await restart();
      expect(await next.unlockWithPin(_pin), PinUnlockResult.wrong);
      expect(await next.unlockWithPin('9731'), PinUnlockResult.unlocked);
      expect(next.biometricsEnabled, isTrue);
    });

    test('the PINs everyone tries first are refused', () {
      expect(AppLockController.isPinAllowed('0000'), isFalse);
      expect(AppLockController.isPinAllowed('1234'), isFalse);
      expect(AppLockController.isPinAllowed(_pin), isTrue);
    });

    test('a damaged record keeps the app locked for every PIN', () async {
      File('$dataDir/${AppLockStore.fileName}').writeAsStringSync('{');

      final controller = await restart();

      expect(controller.isLocked, isTrue);
      expect(await controller.unlockWithPin(_pin), PinUnlockResult.wrong);
      expect(controller.isLocked, isTrue);
    });
  });

  group('the PIN', () {
    test('the right one unlocks', () async {
      final controller = await lockedWithPin();

      expect(await controller.unlockWithPin(_pin), PinUnlockResult.unlocked);
      expect(controller.isLocked, isFalse);
      expect(controller.isEnabled, isTrue);
    });

    test('a wrong one keeps it locked and costs an attempt', () async {
      final controller = await lockedWithPin();

      expect(await controller.unlockWithPin(_wrongPin), PinUnlockResult.wrong);

      expect(controller.isLocked, isTrue);
      expect(controller.failedAttempts, 1);
      expect(controller.remainingAttempts, AppLockController.maxAttempts - 1);
    });

    test('restarting the app does not give the attempts back', () async {
      final controller = await lockedWithPin();
      await controller.unlockWithPin(_wrongPin);
      await controller.unlockWithPin(_wrongPin);

      expect((await restart()).failedAttempts, 2);
    });

    test('two processes count their wrong ones together', () async {
      final app = await lockedWithPin();
      final extension = await restart();

      await Future.wait([
        app.unlockWithPin(_wrongPin),
        extension.unlockWithPin(_wrongPin),
      ]);

      expect((await restart()).failedAttempts, 2);
      expect(
        await app.unlockWithPin(_wrongPin),
        PinUnlockResult.attemptsExhausted,
      );
      expect(
        await extension.unlockWithPin(_pin),
        PinUnlockResult.attemptsExhausted,
      );
      expect(extension.isLocked, isTrue);
    });

    test('is counted against what the other process left', () async {
      final app = await lockedWithPin();
      final extension = await restart();
      await extension.unlockWithPin(_wrongPin);
      await extension.unlockWithPin(_wrongPin);

      expect(
        await app.unlockWithPin(_wrongPin),
        PinUnlockResult.attemptsExhausted,
      );
    });

    test('is counted on disk while it is looked at', () async {
      final store = _WatchedStore(MemoryAppLockStore());
      await createAppLockOn(store).setPin(_pin);
      final controller = createAppLockOn(store);
      await controller.load();
      store.writes.clear();

      await controller.unlockWithPin(_pin);

      expect(store.writes, [1, 0]);
    });

    test('unlocks a lock the other process turned off', () async {
      final app = await lockedWithPin();
      await create().disable();

      expect(await app.unlockWithPin(_wrongPin), PinUnlockResult.unlocked);
      expect(app.isEnabled, isFalse);
      expect(app.isLocked, isFalse);
    });

    test('the right PIN gives the attempts back', () async {
      final controller = await lockedWithPin();
      await controller.unlockWithPin(_wrongPin);
      await controller.unlockWithPin(_pin);

      expect(controller.failedAttempts, 0);
      expect((await restart()).failedAttempts, 0);
    });
  });

  group('the PIN asked for again in an open app', () {
    Future<AppLockController> open() async {
      final controller = create();
      await controller.setPin(_pin);
      return controller;
    }

    test('is confirmed by the right one', () async {
      final controller = await open();

      expect(await controller.confirmPin(_pin), PinUnlockResult.unlocked);
      expect(controller.isEnabled, isTrue);
    });

    test('costs an attempt when wrong and leaves the app open', () async {
      final controller = await open();

      expect(await controller.confirmPin(_wrongPin), PinUnlockResult.wrong);
      expect(controller.remainingAttempts, AppLockController.maxAttempts - 1);
      expect(controller.isLocked, isFalse);
    });

    test('is counted with the wrong ones on the lock screen', () async {
      await (await open()).confirmPin(_wrongPin);

      final next = await restart();
      await next.unlockWithPin(_wrongPin);

      expect(next.remainingAttempts, AppLockController.maxAttempts - 2);
    });

    test('gives the attempts back when right', () async {
      final controller = await open();
      await controller.confirmPin(_wrongPin);

      await controller.confirmPin(_pin);

      expect(controller.failedAttempts, 0);
      expect((await restart()).failedAttempts, 0);
    });

    test('locks and signs every account out when the last is wrong', () async {
      final controller = await open();
      final began = Completer<void>();
      final signedOut = Completer<void>();
      var signOuts = 0;
      controller.attachSignOut(() {
        signOuts++;
        began.complete();
        return signedOut.future;
      });

      PinUnlockResult? last;
      for (
        var attempt = 0;
        attempt < AppLockController.maxAttempts;
        attempt++
      ) {
        last = await controller.confirmPin(_wrongPin);
      }
      await began.future;

      expect(last, PinUnlockResult.attemptsExhausted);
      expect(signOuts, 1);
      expect(controller.isLocked, isTrue);

      final unlocked = Completer<void>();
      controller.addListener(() {
        if (!controller.isLocked) unlocked.complete();
      });
      signedOut.complete();
      await unlocked.future;

      expect(controller.isEnabled, isFalse);
    });

    test('locks after the last wrong one where nothing signs out', () async {
      final controller = await open();

      for (
        var attempt = 0;
        attempt < AppLockController.maxAttempts;
        attempt++
      ) {
        await controller.confirmPin(_wrongPin);
      }

      expect(controller.isLocked, isTrue);
      expect(
        await controller.confirmPin(_pin),
        PinUnlockResult.attemptsExhausted,
      );
    });

    test('does not open a locked app', () async {
      final controller = await lockedWithPin();

      expect(await controller.confirmPin(_pin), PinUnlockResult.unlocked);
      expect(controller.isLocked, isTrue);
    });

    test('is not looked at when the attempt cannot be counted', () async {
      final store = MemoryAppLockStore();
      final controller = createAppLockOn(store);
      await controller.setPin(_pin);
      store.failsToWrite = true;

      expect(await controller.confirmPin(_pin), PinUnlockResult.notCounted);
    });
  });

  group('an attempt that cannot be counted', () {
    late MemoryAppLockStore store;

    Future<AppLockController> start() async {
      final controller = createAppLockOn(store, system: system);
      await controller.load();
      return controller;
    }

    setUp(() async {
      store = MemoryAppLockStore();
      await createAppLockOn(store).setPin(_pin);
      store.failsToWrite = true;
    });

    test('does not look at the PIN, right or wrong', () async {
      final controller = await start();

      expect(await controller.unlockWithPin(_pin), PinUnlockResult.notCounted);
      expect(controller.isLocked, isTrue);
      expect(controller.countingFailed, isTrue);
      expect(
        await controller.unlockWithPin(_wrongPin),
        PinUnlockResult.notCounted,
      );
      expect(controller.failedAttempts, 0);
    });

    test('is not made up for by starting again', () async {
      await (await start()).unlockWithPin(_pin);

      final next = await start();

      expect(await next.unlockWithPin(_pin), PinUnlockResult.notCounted);
      expect(next.isLocked, isTrue);
    });

    test('is over once the record can be written again', () async {
      final controller = await start();
      await controller.unlockWithPin(_pin);
      store.failsToWrite = false;

      expect(await controller.unlockWithPin(_wrongPin), PinUnlockResult.wrong);
      expect(controller.countingFailed, isFalse);
      expect(controller.failedAttempts, 1);
      expect(await controller.unlockWithPin(_pin), PinUnlockResult.unlocked);
      expect(controller.isLocked, isFalse);
    });

    test('leaves the fingerprint or face to unlock', () async {
      store.failsToWrite = false;
      system.kind = BiometricKind.biometrics;
      final setup = await start();
      await setup.setBiometricsEnabled(true, reason: '', cancelLabel: '');
      await setup.unlockWithPin(_wrongPin);
      store.failsToWrite = true;
      final controller = await start();

      await controller.unlockWithBiometrics(reason: '', cancelLabel: '');

      expect(controller.isLocked, isFalse);
    });

    test('is not one where another process holds the lock', () async {
      final controller = await lockedWithPin();
      final holder = await OtherProcessLock.take(dataDir);
      addTearDown(holder.release);

      final unlocking = controller.unlockWithPin(_pin);
      await holder.stillHolds();
      final lockedWhileHeld = controller.isLocked;
      final failedWhileHeld = controller.countingFailed;
      await holder.release();

      expect(await unlocking, PinUnlockResult.unlocked);
      expect(lockedWhileHeld, isTrue);
      expect(failedWhileHeld, isFalse);
      expect(controller.countingFailed, isFalse);
    });

    test('is one where the lock cannot be taken either', () async {
      final controller = await lockedWithPin();
      final lockPath = '$dataDir/${AppLockStore.lockFileName}';
      File(lockPath).deleteSync();
      Directory(lockPath).createSync();

      expect(await controller.unlockWithPin(_pin), PinUnlockResult.notCounted);
      expect(controller.isLocked, isTrue);
      expect(controller.countingFailed, isTrue);
    });
  });

  group('the last wrong PIN', () {
    Future<AppLockController> exhaust(AppLockController controller) async {
      for (
        var attempt = 1;
        attempt < AppLockController.maxAttempts;
        attempt++
      ) {
        expect(
          await controller.unlockWithPin(_wrongPin),
          PinUnlockResult.wrong,
        );
      }
      expect(
        await controller.unlockWithPin(_wrongPin),
        PinUnlockResult.attemptsExhausted,
      );
      return controller;
    }

    test('signs every account out and takes the lock away', () async {
      final controller = await lockedWithPin();
      final signedOut = Completer<void>();
      final began = Completer<void>();
      var signOuts = 0;
      controller.attachSignOut(() {
        signOuts++;
        began.complete();
        return signedOut.future;
      });

      await exhaust(controller);
      await began.future;

      expect(signOuts, 1);
      expect(controller.signOut, AppLockSignOut.running);
      expect(controller.isLocked, isTrue);

      final unlocked = Completer<void>();
      controller.addListener(() {
        if (!controller.isLocked) unlocked.complete();
      });
      signedOut.complete();
      await unlocked.future;

      expect(controller.isEnabled, isFalse);
      expect(controller.signOut, AppLockSignOut.none);
      expect((await restart()).isEnabled, isFalse);
    });

    test('takes no further PIN, not even the right one', () async {
      final controller = await lockedWithPin();
      controller.attachSignOut(() => Completer<void>().future);
      await exhaust(controller);

      expect(
        await controller.unlockWithPin(_pin),
        PinUnlockResult.attemptsExhausted,
      );
      expect(controller.isLocked, isTrue);
    });

    test('keeps the app locked when signing out fails', () async {
      final controller = await lockedWithPin();
      var fail = true;
      controller.attachSignOut(() async {
        if (fail) throw const SocketException('offline');
      });
      final failed = Completer<void>();
      controller.addListener(() {
        if (controller.signOut == AppLockSignOut.failed) failed.complete();
      });

      await exhaust(controller);
      await failed.future;

      expect(controller.isLocked, isTrue);
      expect(controller.isEnabled, isTrue);

      fail = false;
      await controller.signOutEverywhere();

      expect(controller.isLocked, isFalse);
      expect(controller.isEnabled, isFalse);
    });

    test('is finished by the next start if this one did not', () async {
      final controller = await lockedWithPin();
      await exhaust(controller);

      final next = await restart();
      expect(next.isLocked, isTrue);
      expect(next.signOutOwed, isTrue);
      var signOuts = 0;
      next.attachSignOut(() async => signOuts++);
      await next.resumeSignOut();

      expect(signOuts, 1);
      expect(next.isEnabled, isFalse);
    });

    test('says on disk that the sign-out is owed', () async {
      final controller = await lockedWithPin();
      await exhaust(controller);

      final record = (await AppLockStore(dataDir).read())!;
      expect(record.signOutPending, isTrue);
      expect(record.failedAttempts, AppLockController.maxAttempts);
    });

    test('nothing is resumed while attempts are left', () async {
      final controller = await lockedWithPin();
      await controller.unlockWithPin(_wrongPin);
      var signOuts = 0;
      controller.attachSignOut(() async => signOuts++);

      await controller.resumeSignOut();

      expect(signOuts, 0);
      expect(controller.isLocked, isTrue);
    });

    test('forgetting the PIN signs out without using the attempts', () async {
      final controller = await lockedWithPin();
      var signOuts = 0;
      controller.attachSignOut(() async => signOuts++);

      await controller.signOutEverywhere();

      expect(signOuts, 1);
      expect(controller.isLocked, isFalse);
      expect(controller.isEnabled, isFalse);
    });
  });

  group('a sign-out the user asked for', () {
    test('is on disk before the first account goes', () async {
      final controller = await lockedWithPin();
      AppLockRecord? whileSigningOut;
      controller.attachSignOut(() async {
        whileSigningOut = await AppLockStore(dataDir).read();
      });

      await controller.signOutEverywhere();

      expect(whileSigningOut!.signOutPending, isTrue);
      expect(await AppLockStore(dataDir).read(), isNull);
    });

    test('that did not finish leaves nothing to unlock with', () async {
      system.kind = BiometricKind.biometrics;
      final setup = create();
      await setup.setPin(_pin);
      await setup.setBiometricsEnabled(true, reason: '', cancelLabel: '');
      final controller = await restart();
      controller.attachSignOut(() async => throw const SocketException('off'));
      await controller.signOutEverywhere();
      expect(controller.signOut, AppLockSignOut.failed);

      for (final next in [controller, await restart()]) {
        expect(next.isLocked, isTrue);
        expect(next.signOutOwed, isTrue);
        expect(next.failedAttempts, 0);
        expect(
          await next.unlockWithPin(_pin),
          PinUnlockResult.attemptsExhausted,
        );
        expect(next.canUnlockWithBiometrics, isFalse);
        expect(
          await next.unlockWithBiometrics(reason: '', cancelLabel: ''),
          BiometricOutcome.unavailable,
        );
        expect(next.isLocked, isTrue);
      }
    });

    test('is finished by the next start', () async {
      final controller = await lockedWithPin();
      controller.attachSignOut(() async => throw const SocketException('off'));
      await controller.signOutEverywhere();

      final next = await restart();
      var signOuts = 0;
      next.attachSignOut(() async => signOuts++);
      await next.resumeSignOut();

      expect(signOuts, 1);
      expect(next.isEnabled, isFalse);
      expect(next.isLocked, isFalse);
      expect((await restart()).isEnabled, isFalse);
    });

    test('is not called off by an unlocked app either', () async {
      final controller = await lockedWithPin();
      await controller.unlockWithPin(_pin);
      controller.attachSignOut(() async => throw const SocketException('off'));

      await controller.signOutEverywhere();

      expect(controller.isLocked, isTrue);
    });

    test('does not begin unless it can be remembered', () async {
      final store = MemoryAppLockStore();
      await createAppLockOn(store).setPin(_pin);
      final controller = createAppLockOn(store);
      await controller.load();
      var signOuts = 0;
      controller.attachSignOut(() async => signOuts++);
      store.failsToWrite = true;

      await controller.signOutEverywhere();

      expect(signOuts, 0);
      expect(controller.signOut, AppLockSignOut.failed);
      expect(controller.isLocked, isTrue);
      expect(await controller.unlockWithPin(_pin), PinUnlockResult.notCounted);
    });

    test('keeps the lock when the record cannot be removed', () async {
      final store = _WatchedStore(MemoryAppLockStore())..failsToDelete = true;
      await createAppLockOn(store).setPin(_pin);
      final controller = createAppLockOn(store);
      await controller.load();
      controller.attachSignOut(() async {});

      await controller.signOutEverywhere();

      expect(controller.signOut, AppLockSignOut.failed);
      expect(controller.isLocked, isTrue);
      expect(controller.signOutOwed, isTrue);
    });

    test('begun in the app shuts the share extension too', () async {
      final app = await lockedWithPin();
      final extension = await restart();
      app.attachSignOut(() async => throw const SocketException('off'));
      await app.signOutEverywhere();

      expect(
        await extension.unlockWithPin(_pin),
        PinUnlockResult.attemptsExhausted,
      );
      expect(extension.isLocked, isTrue);
      expect(extension.signOutOwed, isTrue);
    });
  });

  group('leaving the app', () {
    Future<AppLockController> unlocked() async {
      final controller = await lockedWithPin();
      await controller.unlockWithPin(_pin);
      return controller;
    }

    test('for less than the grace period keeps it open', () async {
      final controller = await unlocked();

      leaveFor(
        controller,
        AppLockController.gracePeriod - const Duration(seconds: 1),
      );

      expect(controller.isLocked, isFalse);
    });

    test('for the grace period locks it', () async {
      final controller = await unlocked();
      var notified = 0;
      controller.addListener(() => notified++);

      leaveFor(controller, AppLockController.gracePeriod);

      expect(controller.isLocked, isTrue);
      expect(notified, greaterThan(0));
    });

    test('with the clock set back locks it', () async {
      final controller = await unlocked();

      leaveFor(controller, const Duration(hours: -1));

      expect(controller.isLocked, isTrue);
    });

    for (final (name, atLeaving, atReturning) in [
      ('no reading at leaving', null, Duration(hours: 5)),
      ('no reading at returning', Duration(hours: 5), null),
      ('no reading at all', null, null),
      ('a clock that started anew', Duration(hours: 5), Duration(seconds: 3)),
    ]) {
      test('with $name locks it', () async {
        final controller = await unlocked();

        now = atLeaving;
        controller.handleLifecycle(AppLifecycleState.hidden);
        now = atReturning;
        controller.handleLifecycle(AppLifecycleState.resumed);

        expect(controller.isLocked, isTrue);
      });
    }

    test('is measured from when it left, not from later states', () async {
      final controller = await unlocked();

      controller.handleLifecycle(AppLifecycleState.hidden);
      now = now! + AppLockController.gracePeriod;
      controller
        ..handleLifecycle(AppLifecycleState.paused)
        ..handleLifecycle(AppLifecycleState.resumed);

      expect(controller.isLocked, isTrue);
    });

    test('is over when it is on screen again, focused or not', () async {
      final controller = await unlocked();

      controller.handleLifecycle(AppLifecycleState.hidden);
      now = now! + AppLockController.gracePeriod;
      controller.handleLifecycle(AppLifecycleState.inactive);

      expect(controller.isLocked, isTrue);
    });

    test('is not what losing the focus is', () async {
      final controller = await unlocked();

      controller.handleLifecycle(AppLifecycleState.inactive);
      now = now! + AppLockController.gracePeriod * 2;
      controller.handleLifecycle(AppLifecycleState.resumed);

      expect(controller.isLocked, isFalse);
    });

    test('counts each time away by itself', () async {
      final controller = await unlocked();
      final almost = AppLockController.gracePeriod - const Duration(seconds: 1);

      leaveFor(controller, almost);
      leaveFor(controller, almost);

      expect(controller.isLocked, isFalse);
    });

    test('never locks an app without a lock', () async {
      final controller = await restart();

      leaveFor(controller, AppLockController.gracePeriod * 2);

      expect(controller.isLocked, isFalse);
    });

    test('picks up the wrong PINs entered in the share extension', () async {
      final controller = await unlocked();
      final extension = await restart();
      await extension.unlockWithPin(_wrongPin);
      await extension.unlockWithPin(_wrongPin);
      final adopted = Completer<void>();
      controller.addListener(() {
        if (controller.failedAttempts == 2) adopted.complete();
      });

      leaveFor(controller, Duration.zero);
      await adopted.future;

      expect(controller.isLocked, isFalse);
    });

    test(
      'signs out when the share extension took the last wrong PIN',
      () async {
        final controller = await unlocked();
        bool? lockedWhileSigningOut;
        controller.attachSignOut(
          () async => lockedWhileSigningOut = controller.isLocked,
        );
        final extension = await restart();
        for (
          var attempt = 0;
          attempt < AppLockController.maxAttempts;
          attempt++
        ) {
          await extension.unlockWithPin(_wrongPin);
        }
        final lockRemoved = Completer<void>();
        controller.addListener(() {
          if (!controller.isEnabled && !lockRemoved.isCompleted) {
            lockRemoved.complete();
          }
        });

        leaveFor(controller, Duration.zero);
        await lockRemoved.future;

        expect(lockedWhileSigningOut, isTrue);
        expect(controller.signOut, AppLockSignOut.none);
        expect((await restart()).isEnabled, isFalse);
      },
    );
  });

  group('what the system covered while the app was away', () {
    Future<AppLockController> unlocked() async {
      final controller = await lockedWithPin();
      await controller.unlockWithPin(_pin);
      return controller;
    }

    test('is shown only once the lock has shut', () async {
      final controller = await unlocked();
      final lockedWhenShown = <bool>[];
      system.onShowContent = () => lockedWhenShown.add(controller.isLocked);

      controller.handleLifecycle(AppLifecycleState.hidden);
      now = now! + AppLockController.gracePeriod;
      expect(system.shownContent, 0);
      controller.handleLifecycle(AppLifecycleState.inactive);

      expect(lockedWhenShown, [true]);
    });

    test('is shown again after a short time away', () async {
      final controller = await unlocked();

      leaveFor(controller, Duration.zero);

      expect(system.shownContent, 2);
      expect(controller.isLocked, isFalse);
    });

    test('is shown when the app is active again', () async {
      final controller = await unlocked();

      controller.handleLifecycle(AppLifecycleState.inactive);
      expect(system.shownContent, 0);
      controller.handleLifecycle(AppLifecycleState.resumed);

      expect(system.shownContent, 1);
    });
  });

  group('biometrics', () {
    Future<AppLockController> lockedWithBiometrics() async {
      system.kind = BiometricKind.biometrics;
      final controller = create();
      await controller.setPin(_pin);
      await controller.setBiometricsEnabled(true, reason: '', cancelLabel: '');
      system.prompts = 0;
      return restart();
    }

    Future<BiometricOutcome> unlock(AppLockController controller) =>
        controller.unlockWithBiometrics(reason: '', cancelLabel: '');

    test('are off until the user turns them on', () async {
      system.kind = BiometricKind.biometrics;
      final controller = await lockedWithPin();

      expect(controller.biometricKind, BiometricKind.biometrics);
      expect(controller.canUnlockWithBiometrics, isFalse);
      expect(await unlock(controller), BiometricOutcome.unavailable);
      expect(system.prompts, 0);
      expect(controller.isLocked, isTrue);
    });

    test('are only turned on by whom the system recognizes', () async {
      system
        ..kind = BiometricKind.biometrics
        ..outcome = BiometricOutcome.cancelled;
      final controller = create();
      await controller.setPin(_pin);

      final outcome = await controller.setBiometricsEnabled(
        true,
        reason: '',
        cancelLabel: '',
      );

      expect(outcome, BiometricOutcome.cancelled);
      expect(system.prompts, 1);
      expect(controller.biometricsEnabled, isFalse);
      expect((await restart()).biometricsEnabled, isFalse);
    });

    test('are turned off without asking the system', () async {
      final controller = await lockedWithBiometrics();
      await controller.unlockWithPin(_pin);

      await controller.setBiometricsEnabled(false, reason: '', cancelLabel: '');

      expect(system.prompts, 0);
      expect((await restart()).biometricsEnabled, isFalse);
    });

    test('unlock when the system recognizes the user', () async {
      final controller = await lockedWithBiometrics();
      await controller.unlockWithPin(_wrongPin);

      expect(controller.canUnlockWithBiometrics, isTrue);
      expect(await unlock(controller), BiometricOutcome.success);
      expect(controller.isLocked, isFalse);
      expect(controller.failedAttempts, 0);
    });

    for (final outcome in [
      BiometricOutcome.cancelled,
      BiometricOutcome.failed,
      BiometricOutcome.unavailable,
    ]) {
      test('keep the app locked when the answer is ${outcome.name}', () async {
        final controller = await lockedWithBiometrics();
        system.outcome = outcome;

        expect(await unlock(controller), outcome);
        expect(controller.isLocked, isTrue);
        expect(controller.failedAttempts, 0);
      });
    }

    test('are not offered once the device has none enrolled', () async {
      final controller = await lockedWithBiometrics();
      system
        ..kind = null
        ..outcome = BiometricOutcome.unavailable;

      await unlock(controller);

      expect(controller.canUnlockWithBiometrics, isFalse);
      expect(controller.biometricsEnabled, isTrue);
    });

    test('do not stand in for the PIN after the last wrong one', () async {
      final controller = await lockedWithBiometrics();
      controller.attachSignOut(() => Completer<void>().future);
      for (
        var attempt = 0;
        attempt < AppLockController.maxAttempts;
        attempt++
      ) {
        await controller.unlockWithPin(_wrongPin);
      }

      expect(controller.canUnlockWithBiometrics, isFalse);
      expect(await unlock(controller), BiometricOutcome.unavailable);
      expect(controller.isLocked, isTrue);
    });
  });
}

/// Notes what goes to the record, and can refuse to remove it.
class _WatchedStore implements AppLockStore {
  _WatchedStore(this._store);

  final MemoryAppLockStore _store;
  final writes = <int>[];
  bool failsToDelete = false;

  @override
  Future<AppLockRecord?> read() => _store.read();

  @override
  Future<T> transaction<T>(
    Future<T> Function(AppLockTransaction transaction) body,
  ) => _store.transaction((_) => body(_WatchedTransaction(this)));
}

class _WatchedTransaction implements AppLockTransaction {
  _WatchedTransaction(this._watched);

  final _WatchedStore _watched;

  @override
  AppLockRecord? get record => _watched._store.record;

  @override
  Future<void> write(AppLockRecord record) {
    _watched.writes.add(record.failedAttempts);
    return _watched._store.write(record);
  }

  @override
  Future<void> delete() async {
    if (_watched.failsToDelete) {
      throw const FileSystemException('The disk does not answer');
    }
    await _watched._store.delete();
  }
}
