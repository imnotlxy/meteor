import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/app_lock_settings_page.dart';
import 'package:meteor/pages/app_lock/current_pin_page.dart';
import 'package:meteor/pages/app_lock/pin_setup_page.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';

import '../../support/fake_app_lock.dart';

void main() {
  late MemoryAppLockStore store;
  late FakeAppLockSystem system;
  late AppLockController controller;

  final lockSwitch = find.widgetWithText(
    SwitchListTile,
    'Lock Meteor with a PIN',
  );
  final biometricSwitch = find.widgetWithText(
    SwitchListTile,
    'Unlock with fingerprint or face',
  );

  setUp(() {
    store = MemoryAppLockStore();
    system = FakeAppLockSystem();
    controller = createAppLockOn(store, system: system);
  });

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(
      AppLockScope(
        controller: controller,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const AppLockSettingsPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String pin) async {
    for (final digit in pin.split('')) {
      await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  bool isOn(WidgetTester tester, Finder tile) =>
      tester.widget<SwitchListTile>(tile).value;

  testWidgets('an app without a lock only offers to turn it on', (
    tester,
  ) async {
    system.kind = BiometricKind.biometrics;
    await pumpPage(tester);

    expect(isOn(tester, lockSwitch), isFalse);
    expect(find.text('Change PIN'), findsNothing);
    expect(biometricSwitch, findsNothing);
    expect(find.textContaining('After 3 wrong PINs in a row'), findsOneWidget);
    expect(find.textContaining('after 2 minutes'), findsOneWidget);
  });

  testWidgets('the PIN entered twice turns the lock on', (tester) async {
    await pumpPage(tester);

    await tester.tap(lockSwitch);
    await tester.pumpAndSettle();
    expect(find.text('Choose a PIN of 4 digits'), findsOneWidget);
    await enter(tester, '2580');
    expect(find.text('Enter the PIN again'), findsOneWidget);
    expect(controller.isEnabled, isFalse);
    await enter(tester, '2580');

    expect(find.byType(PinSetupPage), findsNothing);
    expect(isOn(tester, lockSwitch), isTrue);
    expect(controller.isLocked, isFalse);
    expect(await store.record!.pin.matches('2580'), isTrue);
    expect(find.text('Change PIN'), findsOneWidget);
  });

  testWidgets('two different PINs start the setup again', (tester) async {
    await pumpPage(tester);
    await tester.tap(lockSwitch);
    await tester.pumpAndSettle();

    await enter(tester, '2580');
    await enter(tester, '2581');

    expect(find.text('The PINs did not match. Start again.'), findsOneWidget);
    expect(find.text('Choose a PIN of 4 digits'), findsOneWidget);
    expect(store.record, isNull);

    await enter(tester, '2581');
    await enter(tester, '2581');

    expect(await store.record!.pin.matches('2581'), isTrue);
  });

  for (final pin in AppLockController.forbiddenPins) {
    testWidgets('$pin is refused as too easy', (tester) async {
      await pumpPage(tester);
      await tester.tap(lockSwitch);
      await tester.pumpAndSettle();

      await enter(tester, pin);

      expect(
        find.text('This PIN is too easy to guess. Choose another.'),
        findsOneWidget,
      );
      expect(find.text('Choose a PIN of 4 digits'), findsOneWidget);
    });
  }

  testWidgets('leaving the setup leaves the lock off', (tester) async {
    await pumpPage(tester);
    await tester.tap(lockSwitch);
    await tester.pumpAndSettle();
    await enter(tester, '2580');

    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(isOn(tester, lockSwitch), isFalse);
    expect(store.record, isNull);
  });

  testWidgets('a lock that cannot be saved says so and stays off', (
    tester,
  ) async {
    store.failsToWrite = true;
    await pumpPage(tester);
    await tester.tap(lockSwitch);
    await tester.pumpAndSettle();
    await enter(tester, '2580');
    await enter(tester, '2580');

    expect(find.text('The app lock could not be saved.'), findsOneWidget);
    expect(isOn(tester, lockSwitch), isFalse);
  });

  group('changing the PIN', () {
    Future<void> open(WidgetTester tester) async {
      await controller.setPin('2580');
      await pumpPage(tester);
      await tester.tap(find.text('Change PIN'));
      await tester.pumpAndSettle();
    }

    testWidgets('asks for the current one, then replaces it', (tester) async {
      await open(tester);

      expect(find.text('Enter your current PIN'), findsOneWidget);
      expect(find.byType(PinSetupPage), findsNothing);
      await enter(tester, '2580');
      expect(find.byType(CurrentPinPage), findsNothing);
      await enter(tester, '9731');
      await enter(tester, '9731');

      expect(await store.record!.pin.matches('9731'), isTrue);
      expect(await store.record!.pin.matches('2580'), isFalse);
    });

    testWidgets('goes no further on a wrong current one, which counts', (
      tester,
    ) async {
      await open(tester);

      await enter(tester, '9731');

      expect(find.text('Wrong PIN. 2 attempts left.'), findsOneWidget);
      expect(find.byType(PinSetupPage), findsNothing);
      expect(store.record!.failedAttempts, 1);

      await enter(tester, '9731');
      await enter(tester, '9731');

      expect(await store.record!.pin.matches('2580'), isTrue);
    });

    testWidgets('is given up by leaving, which changes nothing', (
      tester,
    ) async {
      await open(tester);
      final before = store.record;

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(find.byType(CurrentPinPage), findsNothing);
      expect(find.byType(PinSetupPage), findsNothing);
      expect(store.record, same(before));
    });

    testWidgets('does not take the fingerprint or face instead', (
      tester,
    ) async {
      system.kind = BiometricKind.biometrics;
      await controller.setPin('2580');
      await controller.setBiometricsEnabled(true, reason: '', cancelLabel: '');
      system.prompts = 0;
      await pumpPage(tester);

      await tester.tap(find.text('Change PIN'));
      await tester.pumpAndSettle();

      expect(find.byType(CurrentPinPage), findsOneWidget);
      expect(system.prompts, 0);
      expect(
        find.descendant(
          of: find.byType(CurrentPinPage),
          matching: find.byTooltip('Unlock with fingerprint or face'),
        ),
        findsNothing,
      );
    });

    testWidgets('signs every account out after the last wrong current one', (
      tester,
    ) async {
      var signOuts = 0;
      controller.attachSignOut(() async => signOuts++);
      await open(tester);

      for (
        var attempt = 0;
        attempt < AppLockController.maxAttempts;
        attempt++
      ) {
        await enter(tester, '9731');
      }

      expect(signOuts, 1);
      expect(find.byType(CurrentPinPage), findsNothing);
      expect(find.byType(PinSetupPage), findsNothing);
      expect(store.record, isNull);
    });

    testWidgets('says so when storage cannot be written to', (tester) async {
      await open(tester);
      store.failsToWrite = true;

      await enter(tester, '2580');

      expect(find.textContaining('device storage'), findsOneWidget);
      expect(find.byType(PinSetupPage), findsNothing);
    });
  });

  group('turning the lock off', () {
    Future<void> confirmDialog(WidgetTester tester) async {
      await controller.setPin('2580');
      await pumpPage(tester);
      await tester.tap(lockSwitch);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Turn off'));
      await tester.pumpAndSettle();
    }

    testWidgets('asks first', (tester) async {
      await controller.setPin('2580');
      await pumpPage(tester);

      await tester.tap(lockSwitch);
      await tester.pumpAndSettle();
      expect(find.text('Turn off app lock?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(find.byType(CurrentPinPage), findsNothing);
      expect(isOn(tester, lockSwitch), isTrue);
    });

    testWidgets('takes the current PIN', (tester) async {
      await confirmDialog(tester);

      expect(find.text('Enter your current PIN'), findsOneWidget);
      expect(store.record, isNotNull);
      await enter(tester, '2580');

      expect(find.byType(CurrentPinPage), findsNothing);
      expect(isOn(tester, lockSwitch), isFalse);
      expect(store.record, isNull);
    });

    testWidgets('does not happen on a wrong PIN, which counts', (tester) async {
      await confirmDialog(tester);

      await enter(tester, '9731');

      expect(find.text('Wrong PIN. 2 attempts left.'), findsOneWidget);
      expect(store.record!.failedAttempts, 1);
      expect(controller.isEnabled, isTrue);
    });

    testWidgets('is given up by leaving, which changes nothing', (
      tester,
    ) async {
      await confirmDialog(tester);
      final before = store.record;

      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(isOn(tester, lockSwitch), isTrue);
      expect(store.record, same(before));
    });
  });

  group('biometrics', () {
    testWidgets('are not offered on a device without them', (tester) async {
      await controller.setPin('2580');
      await pumpPage(tester);

      expect(biometricSwitch, findsNothing);
    });

    testWidgets('are named after what the device has', (tester) async {
      system.kind = BiometricKind.faceId;
      await controller.setPin('2580');
      await pumpPage(tester);

      expect(
        find.widgetWithText(SwitchListTile, 'Unlock with Face ID'),
        findsOneWidget,
      );
    });

    testWidgets('turn on once the system recognized the user', (tester) async {
      system.kind = BiometricKind.biometrics;
      await controller.setPin('2580');
      await pumpPage(tester);
      expect(isOn(tester, biometricSwitch), isFalse);

      await tester.tap(biometricSwitch);
      await tester.pumpAndSettle();

      expect(system.prompts, 1);
      expect(isOn(tester, biometricSwitch), isTrue);
      expect(store.record!.biometrics, isTrue);
    });

    testWidgets('stay off without a word when the user cancels', (
      tester,
    ) async {
      system
        ..kind = BiometricKind.biometrics
        ..outcome = BiometricOutcome.cancelled;
      await controller.setPin('2580');
      await pumpPage(tester);

      await tester.tap(biometricSwitch);
      await tester.pumpAndSettle();

      expect(isOn(tester, biometricSwitch), isFalse);
      expect(find.textContaining('could not confirm'), findsNothing);
    });

    testWidgets('stay off and say so when the system fails', (tester) async {
      system
        ..kind = BiometricKind.biometrics
        ..outcome = BiometricOutcome.failed;
      await controller.setPin('2580');
      await pumpPage(tester);

      await tester.tap(biometricSwitch);
      await tester.pumpAndSettle();

      expect(isOn(tester, biometricSwitch), isFalse);
      expect(
        find.text('Could not confirm it is you with fingerprint or face.'),
        findsOneWidget,
      );
    });
  });
}
