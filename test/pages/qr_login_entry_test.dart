import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/pages/devices_page.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/qr_login_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';

import '../support/fake_native.dart';
import '../support/fake_qr_camera.dart';
import '../support/test_settings.dart';

const _signIn = 'Sign in with QR code';
const _letIn = 'Sign in another device';

Map<String, Object?> _probe({
  required bool supportsQrLogin,
  required bool qrLoginCanShow,
}) => {
  'homeserverUrl': 'https://matrix.example.org/',
  'supportsPassword': false,
  'supportsSso': true,
  'supportsOauth': true,
  'ssoOauthAwarePreferred': true,
  'ssoIdentityProviders': <Object>[],
  'supportsQrLogin': supportsQrLogin,
  'qrLoginCanShow': qrLoginCanShow,
  'supportsRegistration': false,
};

void main() {
  late FakeNative native;
  late AppSettingsController settings;

  setUp(() {
    native = FakeNative(
      responses: {
        'qr_login_start': 1,
        'qr_login_grant': 1,
        'list_devices': [
          {
            'deviceId': 'CURRENT',
            'displayName': 'Meteor',
            'lastSeenIp': null,
            'lastSeenTs': null,
            'isCurrentDevice': true,
            'hasEncryptionKeys': true,
            'isVerified': true,
            'isCrossSigned': true,
          },
        ],
      },
    );
    MeteorNative.instanceForTesting = native;
    settings = createTestSettings();
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    QrCameraBackend.debugOverride = null;
    settings.dispose();
  });

  void camera({required bool present}) =>
      QrCameraBackend.debugOverride = FakeQrCamera(present: present);

  Future<void> show(WidgetTester tester, Widget page) async {
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: page,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> showLoginMethods(
    WidgetTester tester, {
    required bool supportsQrLogin,
    required bool qrLoginCanShow,
    AccountSummary? signInAgainTo,
  }) async {
    native.responses['probe_login_types'] = _probe(
      supportsQrLogin: supportsQrLogin,
      qrLoginCanShow: qrLoginCanShow,
    );
    await show(tester, LoginPage(signInAgainTo: signInAgainTo));
    if (signInAgainTo == null) {
      await tester.enterText(find.byType(TextFormField), 'example.org');
    }
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Continue with Single Sign-On'), findsOneWidget);
  }

  /// A page that waits spins without end, so settling is a route's time.
  Future<void> routeSettles(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
  }

  QrLoginPage openedPage(WidgetTester tester) =>
      tester.widget<QrLoginPage>(find.byType(QrLoginPage));

  group('the login page', () {
    testWidgets('offers no QR code where the server lacks what it takes', (
      tester,
    ) async {
      camera(present: true);
      await showLoginMethods(
        tester,
        supportsQrLogin: false,
        qrLoginCanShow: false,
      );
      expect(find.text(_signIn), findsNothing);
    });

    testWidgets('offers none without a camera when it can only scan', (
      tester,
    ) async {
      camera(present: false);
      await showLoginMethods(
        tester,
        supportsQrLogin: true,
        qrLoginCanShow: false,
      );
      expect(find.text(_signIn), findsNothing);
    });

    testWidgets('scans with a camera, for the server it probed', (
      tester,
    ) async {
      camera(present: true);
      await showLoginMethods(
        tester,
        supportsQrLogin: true,
        qrLoginCanShow: false,
      );
      await tester.tap(find.text(_signIn));
      await routeSettles(tester);

      final page = openedPage(tester);
      expect(page.serverNameOrUrl, 'https://matrix.example.org/');
      expect((page.canScan, page.canShow), (true, false));
    });

    testWidgets('only shows a code without a camera', (tester) async {
      camera(present: false);
      await showLoginMethods(
        tester,
        supportsQrLogin: true,
        qrLoginCanShow: true,
      );
      await tester.tap(find.text(_signIn));
      await routeSettles(tester);

      final page = openedPage(tester);
      expect((page.canScan, page.canShow), (false, true));
    });

    testWidgets('offers none for signing in again, as the other device '
        'decides the account', (tester) async {
      camera(present: true);
      await showLoginMethods(
        tester,
        supportsQrLogin: true,
        qrLoginCanShow: true,
        signInAgainTo: const AccountSummary(
          id: 'a',
          userId: '@me:example.org',
          homeserverUrl: 'https://matrix.example.org/',
          needsSignIn: true,
        ),
      );
      expect(find.text(_signIn), findsNothing);
    });
  });

  group('the devices page', () {
    Future<void> showDevices(
      WidgetTester tester, {
      required Object? support,
    }) async {
      native.responses['qr_login_support'] = support;
      await show(tester, const DevicesPage());
      expect(find.text('Meteor'), findsOneWidget);
    }

    testWidgets('lets no device in where the server lacks what it takes', (
      tester,
    ) async {
      camera(present: true);
      await showDevices(tester, support: {'canScan': false, 'canShow': false});
      expect(find.text(_letIn), findsNothing);
    });

    testWidgets('lets none in when the server could not be asked', (
      tester,
    ) async {
      camera(present: true);
      await showDevices(tester, support: FakeNative.notFaked);
      expect(find.text(_letIn), findsNothing);
    });

    testWidgets('lets none in without a camera when it can only scan', (
      tester,
    ) async {
      camera(present: false);
      await showDevices(tester, support: {'canScan': true, 'canShow': false});
      expect(find.text(_letIn), findsNothing);
    });

    testWidgets('shows a code without a camera, and reloads the devices '
        'when the page closes', (tester) async {
      camera(present: false);
      await showDevices(tester, support: {'canScan': true, 'canShow': true});
      await tester.tap(find.text(_letIn));
      await routeSettles(tester);

      final page = openedPage(tester);
      expect(page.serverNameOrUrl, isNull);
      expect((page.canScan, page.canShow), (false, true));

      final loads = native.argsOf('list_devices').length;
      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await routeSettles(tester);
      expect(native.argsOf('list_devices'), hasLength(loads + 1));
    });

    testWidgets('scans with a camera', (tester) async {
      camera(present: true);
      await showDevices(tester, support: {'canScan': true, 'canShow': false});
      await tester.tap(find.text(_letIn));
      await routeSettles(tester);

      expect(
        (openedPage(tester).canScan, openedPage(tester).canShow),
        (true, false),
      );
    });
  });
}
