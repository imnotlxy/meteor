import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/app_lock_gate.dart';
import 'package:meteor/pages/app_lock/app_lock_screen.dart';
import 'package:meteor/pages/app_lock/pin_pad.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';

import '../../support/fake_app_lock.dart';

const _pin = '2580';
const _secret = 'A chat nobody may read';

void main() {
  late MemoryAppLockStore store;
  late FakeAppLockSystem system;
  late AppLockController controller;
  late Duration now;
  final lockNavigatorKey = GlobalKey<NavigatorState>();

  setUp(() {
    store = MemoryAppLockStore();
    system = FakeAppLockSystem();
    now = const Duration(hours: 5);
  });

  /// An app that was locked with [_pin] and has just been started.
  Future<void> pumpLockedApp(
    WidgetTester tester, {
    bool biometrics = false,
    BiometricOutcome promptAnswer = BiometricOutcome.success,
    int wrongPinsBefore = 0,
    Future<void> Function()? signOut,
    bool reducedMotion = false,
    VoidCallback? onSecretTapped,
  }) async {
    final setup = createAppLockOn(store, system: system);
    await setup.setPin(_pin);
    if (biometrics) {
      await setup.setBiometricsEnabled(true, reason: '', cancelLabel: '');
      system
        ..prompts = 0
        ..outcome = promptAnswer;
    }
    if (wrongPinsBefore > 0) {
      final earlierRun = createAppLockOn(store, system: system);
      await earlierRun.load();
      for (var attempt = 0; attempt < wrongPinsBefore; attempt++) {
        await earlierRun.unlockWithPin('1111');
      }
    }
    controller = createAppLockOn(store, system: system, clock: () => now);
    await controller.load();
    if (signOut != null) {
      controller.attachSignOut(signOut);
    }
    await tester.pumpWidget(
      AppLockScope(
        controller: controller,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: reducedMotion),
            child: AppLockGate(
              lockNavigatorKey: lockNavigatorKey,
              child: child!,
            ),
          ),
          home: Scaffold(
            body: Column(
              children: [
                GestureDetector(
                  onTap: onSecretTapped,
                  child: const Text(_secret),
                ),
                const TextField(autofocus: true),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> enter(WidgetTester tester, String pin) async {
    for (final digit in pin.split('')) {
      await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  void expectLocked() {
    expect(find.byType(AppLockScreen), findsOneWidget);
    expect(find.text(_secret), findsNothing);
    expect(find.bySemanticsLabel(_secret), findsNothing);
  }

  void expectOpen() {
    expect(find.byType(AppLockScreen), findsNothing);
    expect(find.text(_secret).hitTestable(), findsOneWidget);
  }

  testWidgets('a locked app shows the lock screen and nothing behind it', (
    tester,
  ) async {
    await pumpLockedApp(tester);

    expectLocked();
    expect(find.text('Enter your PIN'), findsOneWidget);
    expect(find.text('Forgot PIN?'), findsNothing);
  });

  testWidgets('what is typed while locked does not reach the app behind', (
    tester,
  ) async {
    await pumpLockedApp(tester);

    final field = tester.widget<EditableText>(
      find.byType(EditableText, skipOffstage: false),
    );
    expect(field.focusNode.hasFocus, isFalse);
  });

  testWidgets('the PIN opens the app as it was', (tester) async {
    await pumpLockedApp(tester);

    await enter(tester, _pin);

    expectOpen();
  });

  testWidgets('a wrong PIN says how many attempts are left', (tester) async {
    await pumpLockedApp(tester);

    await enter(tester, '1111');

    expectLocked();
    expect(find.text('Wrong PIN. 2 attempts left.'), findsOneWidget);

    await enter(tester, '2222');

    expect(find.text('Wrong PIN. 1 attempt left.'), findsOneWidget);
  });

  testWidgets('a wrong PIN shakes the dots', (tester) async {
    final dots = find.byWidgetPredicate(
      (widget) =>
          widget is Container &&
          widget.decoration is BoxDecoration &&
          (widget.decoration! as BoxDecoration).shape == BoxShape.circle,
    );
    await pumpLockedApp(tester);
    final restingLeft = tester.getTopLeft(dots.first).dx;

    for (final digit in '1111'.split('')) {
      await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
      await tester.pump();
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));

    expect(tester.getTopLeft(dots.first).dx, greaterThan(restingLeft + 4));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(dots.first).dx, restingLeft);
  });

  testWidgets('a long notice wraps and leaves the keys their size', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpLockedApp(tester);
    final keysBefore = tester.getRect(find.byType(PinPad));
    store.failsToWrite = true;

    await enter(tester, _pin);

    expect(find.textContaining('device storage'), findsOneWidget);
    expect(tester.getRect(find.byType(PinPad)).size, keysBefore.size);
  });

  testWidgets('storage that cannot be written to says so and opens nothing', (
    tester,
  ) async {
    const notice =
        "Can't write to device storage, so the PIN was not checked. "
        'Free up space and try again.';
    await pumpLockedApp(tester);
    store.failsToWrite = true;

    await enter(tester, _pin);

    expectLocked();
    expect(find.text(notice), findsOneWidget);

    store.failsToWrite = false;
    await enter(tester, '1111');

    expect(find.text(notice), findsNothing);
    expect(find.text('Wrong PIN. 2 attempts left.'), findsOneWidget);

    await enter(tester, _pin);

    expectOpen();
  });

  testWidgets('a sign-out the start before did not finish goes on', (
    tester,
  ) async {
    final earlierRun = createAppLockOn(store, system: system);
    await earlierRun.setPin(_pin);
    earlierRun.attachSignOut(() async => throw const SocketException('off'));
    await earlierRun.signOutEverywhere();
    final signedOut = Completer<void>();
    controller = createAppLockOn(store, system: system);
    await controller.load();
    controller.attachSignOut(() => signedOut.future);
    await tester.pumpWidget(
      AppLockScope(
        controller: controller,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) =>
              AppLockGate(lockNavigatorKey: lockNavigatorKey, child: child!),
          home: const Scaffold(body: Text(_secret)),
        ),
      ),
    );
    await tester.pump();

    expectLocked();
    expect(find.byKey(const ValueKey('pin-key-1')), findsNothing);
    expect(find.text('Signing out of every account…'), findsOneWidget);

    unawaited(controller.resumeSignOut());
    signedOut.complete();
    await tester.pumpAndSettle();

    expectOpen();
  });

  testWidgets('a start after a wrong PIN still says what is left', (
    tester,
  ) async {
    await pumpLockedApp(tester, wrongPinsBefore: 1);

    expect(find.text('2 attempts left.'), findsOneWidget);
  });

  testWidgets('the last wrong PIN signs out and then opens the app', (
    tester,
  ) async {
    final signedOut = Completer<void>();
    await pumpLockedApp(tester, signOut: () => signedOut.future);

    await enter(tester, '1111');
    await enter(tester, '1111');
    for (final digit in '1111'.split('')) {
      await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
      await tester.pump();
    }
    await tester.pump();

    expectLocked();
    expect(find.text('Signing out of every account…'), findsOneWidget);
    expect(find.byKey(const ValueKey('pin-key-1')), findsNothing);

    signedOut.complete();
    await tester.pumpAndSettle();

    expectOpen();
    expect(controller.isEnabled, isFalse);
  });

  testWidgets('a sign-out that fails waits for the user to try again', (
    tester,
  ) async {
    var fail = true;
    var signOuts = 0;
    await pumpLockedApp(
      tester,
      signOut: () async {
        signOuts++;
        if (fail) throw const SocketException('offline');
      },
    );

    await tester.tap(find.text('Forgot PIN?'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Sign out'));
    await tester.pumpAndSettle();

    expectLocked();
    expect(find.text('Signing out did not finish.'), findsOneWidget);
    expect(signOuts, 1);

    fail = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expectOpen();
    expect(signOuts, 2);
  });

  testWidgets('forgetting the PIN asks before it signs out', (tester) async {
    var signOuts = 0;
    await pumpLockedApp(tester, signOut: () async => signOuts++);

    await tester.tap(find.text('Forgot PIN?'));
    await tester.pumpAndSettle();
    expect(find.textContaining('signing out of every account'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(signOuts, 0);
    expectLocked();
    expect(find.text('Enter your PIN'), findsOneWidget);
  });

  testWidgets('leaving for the grace period locks the app again', (
    tester,
  ) async {
    await pumpLockedApp(tester);
    await enter(tester, _pin);

    controller.handleLifecycle(AppLifecycleState.hidden);
    now += AppLockController.gracePeriod;
    controller.handleLifecycle(AppLifecycleState.resumed);
    await tester.pump();

    expectLocked();
  });

  group('unlocking', () {
    final leavingLockScreen = find.descendant(
      of: find.byType(AppLockGate),
      matching: find.byType(RawImage),
    );

    double lockScreenOpacity(WidgetTester tester) => tester
        .widget<FadeTransition>(
          find
              .ancestor(
                of: leavingLockScreen,
                matching: find.byType(FadeTransition),
              )
              .first,
        )
        .opacity
        .value;

    double lockScreenScale(WidgetTester tester) => tester
        .widget<ScaleTransition>(
          find
              .ancestor(
                of: leavingLockScreen,
                matching: find.byType(ScaleTransition),
              )
              .first,
        )
        .scale
        .value;

    double appScale(WidgetTester tester) => tester
        .widget<ScaleTransition>(
          find
              .ancestor(
                of: find.text(_secret),
                matching: find.byType(ScaleTransition),
              )
              .last,
        )
        .scale
        .value;

    /// What shows around the app while it is smaller than the window.
    Color appBacking(WidgetTester tester) => tester
        .widget<ColoredBox>(
          find
              .ancestor(
                of: find.byWidget(
                  tester.widget<ScaleTransition>(
                    find
                        .ancestor(
                          of: find.text(_secret),
                          matching: find.byType(ScaleTransition),
                        )
                        .last,
                  ),
                ),
                matching: find.byType(ColoredBox),
              )
              .first,
        )
        .color;

    ColorScheme colorScheme(WidgetTester tester) =>
        Theme.of(tester.element(find.text(_secret))).colorScheme;

    bool fieldHasFocus(WidgetTester tester) => tester
        .widget<EditableText>(find.byType(EditableText))
        .focusNode
        .hasFocus;

    /// Enters the PIN and lets the lock take it, without waiting for
    /// anything to settle.
    Future<void> unlock(WidgetTester tester) async {
      for (final digit in _pin.split('')) {
        await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
        await tester.pump();
      }
      await tester.pump();
      expect(controller.isLocked, isFalse);
    }

    testWidgets('the lock screen grows and fades away, then the app comes '
        'forward, which takes no tap or key before it is gone', (tester) async {
      var taps = 0;
      await pumpLockedApp(tester, onSecretTapped: () => taps++);

      await unlock(tester);

      expect(find.byType(AppLockScreen), findsNothing);
      expect(lockScreenOpacity(tester), 1);
      expect(lockScreenScale(tester), 1);
      expect(appScale(tester), 0.92);
      expect(appBacking(tester), colorScheme(tester).surface);
      expect(find.text(_secret), findsOneWidget);

      // Halfway out the lock screen has done most of its growing while it
      // still mostly shows; the app waits for it.
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        lockScreenOpacity(tester),
        closeTo(1 - Easing.emphasizedAccelerate.transform(0.5), 0.001),
      );
      expect(
        lockScreenScale(tester),
        closeTo(1 + 0.1 * Easing.standardDecelerate.transform(0.5), 0.001),
      );
      expect(lockScreenScale(tester), greaterThan(1.07));
      expect(appScale(tester), 0.92);

      // Once the lock screen is gone the app still has most of its growing
      // ahead, in plain sight.
      await tester.pump(const Duration(milliseconds: 100));
      expect(lockScreenOpacity(tester), 0);
      expect(
        appScale(tester),
        closeTo(
          0.92 + 0.08 * Curves.easeInOutCubic.transform(0.2 / 0.7),
          0.001,
        ),
      );
      expect(appScale(tester), lessThan(0.96));
      await tester.tap(find.text(_secret), warnIfMissed: false);
      expect(taps, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(fieldHasFocus(tester), isFalse);

      await tester.pump(const Duration(milliseconds: 201));
      expect(leavingLockScreen, findsNothing);
      expect(appScale(tester), 1);
      expect(appBacking(tester).a, 0);
      expectOpen();
      await tester.tap(find.text(_secret));
      expect(taps, 1);
    });

    testWidgets('a lock during the fade puts the lock screen back at once', (
      tester,
    ) async {
      await pumpLockedApp(tester);
      await unlock(tester);
      await tester.pump(const Duration(milliseconds: 50));

      controller.handleLifecycle(AppLifecycleState.hidden);
      now += AppLockController.gracePeriod;
      controller.handleLifecycle(AppLifecycleState.resumed);
      await tester.pump();

      expect(leavingLockScreen, findsNothing);
      expectLocked();
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('under reduced motion the app is there at once', (
      tester,
    ) async {
      var taps = 0;
      await pumpLockedApp(
        tester,
        reducedMotion: true,
        onSecretTapped: () => taps++,
      );

      await unlock(tester);

      expect(leavingLockScreen, findsNothing);
      expectOpen();
      await tester.tap(find.text(_secret));
      expect(taps, 1);
    });

    testWidgets('locking shows no trace of the app in between', (tester) async {
      await pumpLockedApp(tester);
      await enter(tester, _pin);

      controller.handleLifecycle(AppLifecycleState.hidden);
      now += AppLockController.gracePeriod;
      controller.handleLifecycle(AppLifecycleState.resumed);
      await tester.pump();

      expect(leavingLockScreen, findsNothing);
      expectLocked();
    });
  });

  group('biometrics', () {
    final button = find.byKey(const ValueKey('app-lock-biometrics'));

    testWidgets('are not offered unless turned on', (tester) async {
      system.kind = BiometricKind.biometrics;
      await pumpLockedApp(tester);

      expect(button, findsNothing);
      expect(system.prompts, 0);
    });

    testWidgets('are asked for at once and open the app', (tester) async {
      system.kind = BiometricKind.biometrics;
      await pumpLockedApp(tester, biometrics: true);
      await tester.pumpAndSettle();

      expect(system.prompts, 1);
      expectOpen();
    });

    testWidgets('are asked for once, and again with the button', (
      tester,
    ) async {
      system.kind = BiometricKind.biometrics;
      await pumpLockedApp(
        tester,
        biometrics: true,
        promptAnswer: BiometricOutcome.cancelled,
      );
      await tester.pumpAndSettle();

      expectLocked();
      expect(system.prompts, 1);
      expect(button, findsOneWidget);

      system.outcome = BiometricOutcome.success;
      await tester.tap(button);
      await tester.pumpAndSettle();

      expect(system.prompts, 2);
      expectOpen();
    });

    testWidgets('have a button screen readers can name and press', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      system.kind = BiometricKind.biometrics;
      await pumpLockedApp(
        tester,
        biometrics: true,
        promptAnswer: BiometricOutcome.cancelled,
      );
      await tester.pumpAndSettle();

      expect(
        tester.getSemantics(
          find.bySemanticsLabel('Unlock with fingerprint or face'),
        ),
        isSemantics(isButton: true, hasTapAction: true),
      );

      system.outcome = BiometricOutcome.success;
      tester.semantics.tap(
        find.semantics.byLabel('Unlock with fingerprint or face'),
      );
      await tester.pumpAndSettle();

      expectOpen();
      semantics.dispose();
    });
  });

  testWidgets('the share extension gets a way out instead of a sign-out', (
    tester,
  ) async {
    final setup = createAppLockOn(store, system: system);
    await setup.setPin(_pin);
    controller = createAppLockOn(store, system: system);
    await controller.load();
    var cancelled = 0;
    await tester.pumpWidget(
      AppLockScope(
        controller: controller,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AppLockScreen(onCancel: () => cancelled++),
        ),
      ),
    );

    expect(find.text('Forgot PIN?'), findsNothing);
    await tester.tap(find.byType(CloseButton));
    expect(cancelled, 1);

    for (var attempt = 0; attempt < AppLockController.maxAttempts; attempt++) {
      await enter(tester, '1111');
    }

    expect(
      find.text('Too many wrong PINs. Open Meteor to go on.'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('pin-key-1')), findsNothing);
    expect(controller.isLocked, isTrue);
  });

  testWidgets('the share extension leaves an unfinished sign-out to the app', (
    tester,
  ) async {
    final app = createAppLockOn(store, system: system);
    await app.setPin(_pin);
    app.attachSignOut(() async => throw const SocketException('off'));
    await app.signOutEverywhere();
    controller = createAppLockOn(store, system: system);
    await controller.load();
    await tester.pumpWidget(
      AppLockScope(
        controller: controller,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: AppLockScreen(onCancel: () {}),
        ),
      ),
    );

    expect(
      find.text('Signing out did not finish. Open Meteor to go on.'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('pin-key-1')), findsNothing);
  });
}
