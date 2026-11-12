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
  late DateTime now;

  setUp(() {
    dataDir = createAppLockDir();
    system = FakeAppLockSystem();
    now = DateTime(2026, 11, 11, 12);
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
    now = now.add(away);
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

    test('the right PIN gives the attempts back', () async {
      final controller = await lockedWithPin();
      await controller.unlockWithPin(_wrongPin);
      await controller.unlockWithPin(_pin);

      expect(controller.failedAttempts, 0);
      expect((await restart()).failedAttempts, 0);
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
      var signOuts = 0;
      controller.attachSignOut(() {
        signOuts++;
        return signedOut.future;
      });

      await exhaust(controller);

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
      expect(next.attemptsExhausted, isTrue);
      var signOuts = 0;
      next.attachSignOut(() async => signOuts++);
      await next.resumeSignOut();

      expect(signOuts, 1);
      expect(next.isEnabled, isFalse);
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

    test('is not what losing the focus is', () async {
      final controller = await unlocked();

      controller.handleLifecycle(AppLifecycleState.inactive);
      now = now.add(AppLockController.gracePeriod * 2);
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
