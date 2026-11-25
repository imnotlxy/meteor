import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/main.dart';
import 'package:meteor/pages/app_lock/app_lock_gate.dart';
import 'package:meteor/pages/app_lock/app_lock_screen.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/app_lock/app_lock_controller.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/theme/app_fonts.dart';

import 'support/fake_app_lock.dart';
import 'support/fake_native.dart';
import 'support/test_settings.dart';
import 'support/fake_notification_service.dart';

const _pin = '2580';

/// The lock as the whole app has it: over every page, in front of the back
/// button, and finishing a sign-out the last run owed.
void main() {
  late MemoryAppLockStore store;
  late FakeNative native;
  late List<String> platformCalls;

  setUp(() async {
    store = MemoryAppLockStore();
    await createAppLockOn(store).setPin(_pin);
    native = FakeNative(
      responses: {
        'configure_storage': null,
        'list_accounts': {'accounts': <Object>[]},
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
    platformCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          platformCalls.add(call.method);
          return null;
        });
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<AppLockController> pumpApp(WidgetTester tester) async {
    final appLock = AppLockController(
      store: store,
      system: FakeAppLockSystem(),
      pinIterations: testPinIterations,
    );
    await appLock.load();
    final settings = createTestSettings();
    await tester.runAsync(settings.load);
    await tester.pumpWidget(
      MainApp(
        dataDir: '/unused',
        settings: settings,
        initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
        notificationService: FakeNotificationService(),
        appLock: appLock,
      ),
    );
    return appLock;
  }

  Future<void> enter(WidgetTester tester, String pin) async {
    for (final digit in pin.split('')) {
      await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  testWidgets('a locked app starts with the lock screen over its pages', (
    tester,
  ) async {
    await pumpApp(tester);
    native.emit('session_restored', false);
    await tester.pumpAndSettle();

    expect(find.byType(AppLockScreen), findsOneWidget);
    expect(find.byType(LoginPage), findsNothing);

    await enter(tester, _pin);

    expect(find.byType(AppLockScreen), findsNothing);
    expect(find.byType(LoginPage), findsOneWidget);
  });

  testWidgets('the frame of the wide room list shows around the app as it '
      'grows in after unlocking', (tester) async {
    tester.view
      ..physicalSize = const Size(1400, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    native = FakeNative(
      rooms: const [],
      responses: {
        ...chatRoomResponses,
        'space_list': <Object>[],
        'account_info': {'matrixId': '@me:localhost', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
        'list_accounts': {'accounts': <Object>[]},
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
    await pumpApp(tester);
    native.emit('session_restored', true);
    await tester.pumpAndSettle();
    final colorScheme = Theme.of(tester.element(find.byType(AppLockScreen)))
        .colorScheme;
    final aroundApp = find.descendant(
      of: find.byType(AppLockGate),
      matching: find.byWidgetPredicate(
        (widget) => widget is ColoredBox && widget.child is ScaleTransition,
      ),
    );

    for (final digit in _pin.split('')) {
      await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 100));

    expect(
      tester.widget<ColoredBox>(aroundApp).color,
      colorScheme.surfaceContainer,
    );

    await tester.pumpAndSettle();

    expect(tester.widget<ColoredBox>(aroundApp).color, Colors.transparent);
  });

  testWidgets('the back button leaves a locked app instead of its pages', (
    tester,
  ) async {
    await pumpApp(tester);
    native.emit('session_restored', false);
    await tester.pumpAndSettle();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(platformCalls, contains('SystemNavigator.pop'));
    expect(find.byType(AppLockScreen), findsOneWidget);
  });

  testWidgets('the back button first closes what the lock screen has open', (
    tester,
  ) async {
    await pumpApp(tester);
    native.emit('session_restored', false);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Forgot PIN?'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(platformCalls, isNot(contains('SystemNavigator.pop')));
  });

  testWidgets('a sign-out the last run owed is finished by this one', (
    tester,
  ) async {
    store.record = store.record!.copyWith(
      failedAttempts: AppLockController.maxAttempts,
    );
    final appLock = await pumpApp(tester);
    await tester.pump();
    expect(find.byType(AppLockScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('pin-key-1')), findsNothing);

    native.emit('session_restored', false);
    await tester.pumpAndSettle();

    expect(appLock.isEnabled, isFalse);
    expect(store.record, isNull);
    expect(find.byType(LoginPage), findsOneWidget);
  });
}
