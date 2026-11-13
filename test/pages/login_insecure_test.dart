import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

Map<String, Object?> _probed(String homeserverUrl, {String? insecure}) => {
  'homeserverUrl': homeserverUrl,
  'supportsPassword': true,
  'supportsSso': false,
  'supportsOauth': false,
  'ssoOauthAwarePreferred': false,
  'ssoIdentityProviders': <Object>[],
  'supportsQrLogin': false,
  'qrLoginCanShow': false,
  'supportsRegistration': false,
  'insecure': insecure,
};

Finder _field(String label) => find.widgetWithText(TextFormField, label);

final _dialogTitle = find.text('Connection without encryption');
final _goOn = find.text('Continue without encryption');

void main() {
  late FakeNative native;
  late AppSettingsController settings;

  setUp(() {
    native = FakeNative();
    MeteorNative.instanceForTesting = native;
    settings = createTestSettings();
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    settings.dispose();
  });

  Future<void> probe(WidgetTester tester, String server) async {
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: const MaterialApp(
          locale: Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: LoginPage(),
        ),
      ),
    );
    await tester.enterText(_field('Server Name or URL'), server);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
  }

  testWidgets('a homeserver with HTTPS signs in without being asked about', (
    tester,
  ) async {
    native.responses['probe_login_types'] = _probed(
      'https://matrix.example.org/',
    );

    await probe(tester, 'example.org');

    expect(_dialogTitle, findsNothing);
    expect(_field('Password'), findsOneWidget);
  });

  testWidgets('plain HTTP is asked about before anything is signed in to, '
      'and turning it down stays at the address', (tester) async {
    native.responses['probe_login_types'] = _probed(
      'http://matrix.example.org/',
      insecure: 'plaintext',
    );

    await probe(tester, 'http://matrix.example.org');

    expect(_dialogTitle, findsOneWidget);
    expect(
      find.textContaining("http://matrix.example.org/ doesn't use HTTPS"),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(_dialogTitle, findsNothing);
    expect(_field('Password'), findsNothing);
    expect(_field('Server Name or URL'), findsOneWidget);
    expect(settings.lastLoginServer, isNull);
  });

  testWidgets('plain HTTP the user accepts goes on to the login', (
    tester,
  ) async {
    native.responses['probe_login_types'] = _probed(
      'http://192.168.1.2:8008/',
      insecure: 'plaintext',
    );

    await probe(tester, 'http://192.168.1.2:8008');
    await tester.tap(_goOn);
    await tester.pumpAndSettle();

    expect(_dialogTitle, findsNothing);
    expect(_field('Password'), findsOneWidget);
    expect(native.commands.map((command) => command.name), [
      'probe_login_types',
    ]);
  });

  testWidgets('an HTTPS lookup ending at plain HTTP names both ends', (
    tester,
  ) async {
    native.responses['probe_login_types'] = _probed(
      'http://matrix.example.org/',
      insecure: 'downgraded',
    );

    await probe(tester, 'example.org');

    expect(
      find.textContaining(
        'example.org was looked up over HTTPS, but it names '
        'http://matrix.example.org/ as its homeserver',
      ),
      findsOneWidget,
    );
    await tester.tap(_goOn);
    await tester.pumpAndSettle();
    expect(_field('Password'), findsOneWidget);
  });
}
