import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/about_page.dart';
import 'package:meteor/pages/developer_options_page.dart';
import 'package:meteor/pages/licenses_page.dart';
import 'package:meteor/pages/privacy_policy_page.dart';
import 'package:meteor/services/rust_licenses.dart';
import 'package:meteor/services/sound_licenses.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../support/test_settings.dart';

final _version = find.widgetWithText(ListTile, 'Version');
final _licenses = find.widgetWithText(ListTile, 'Open source licenses');
final _privacyPolicy = find.widgetWithText(ListTile, 'Privacy policy');
final _developerOptions = find.widgetWithText(ListTile, 'Developer options');

void _mockVersion(String version, String buildNumber) {
  PackageInfo.setMockInitialValues(
    appName: 'Meteor',
    packageName: 'cc.lxy.meteor',
    version: version,
    buildNumber: buildNumber,
    buildSignature: '',
  );
}

void main() {
  late AppSettingsController settings;

  setUp(() => _mockVersion('1.2.3', '4'));
  tearDown(LicenseRegistry.reset);
  // The bundle keeps the loaded policy as a future of this test's fake clock,
  // which a later test awaiting it would wait on forever.
  tearDown(() => rootBundle.evict(privacyPolicyAsset));

  Future<void> pumpAbout(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.runAsync(settings.load);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const AboutPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Waits for what the license pages load in isolates, which the fake clock
  /// of the test does not run.
  Future<void> settleLoading(WidgetTester tester) async {
    await tester.pump();
    final loading = find.byType(CircularProgressIndicator, skipOffstage: false);
    while (loading.evaluate().isNotEmpty) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  Future<void> tapVersion(WidgetTester tester, int times) async {
    for (var tap = 0; tap < times; tap++) {
      await tester.tap(_version);
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  testWidgets('shows the app name, version and build number', (tester) async {
    await pumpAbout(tester);

    expect(find.text('Meteor'), findsOneWidget);
    expect(
      find.descendant(of: _version, matching: find.text('1.2.3 (4)')),
      findsOneWidget,
    );
  });

  testWidgets('leaves out a build number the platform does not have', (
    tester,
  ) async {
    _mockVersion('1.2.3', '');
    await pumpAbout(tester);

    expect(
      find.descendant(of: _version, matching: find.text('1.2.3')),
      findsOneWidget,
    );
  });

  testWidgets('a run of taps on the version turns on the developer options', (
    tester,
  ) async {
    await pumpAbout(tester);

    await tapVersion(tester, developerOptionsTaps - 1);
    expect(settings.developerOptionsEnabled, isFalse);
    expect(_developerOptions, findsNothing);

    await tapVersion(tester, 1);
    expect(settings.developerOptionsEnabled, isTrue);

    await tester.tap(_developerOptions);
    await tester.pumpAndSettle();
    expect(find.byType(DeveloperOptionsPage), findsOneWidget);
  });

  testWidgets('opens the privacy policy', (tester) async {
    await pumpAbout(tester);

    await tester.tap(_privacyPolicy);
    await settleLoading(tester);

    expect(find.byType(PrivacyPolicyPage), findsOneWidget);
    expect(find.byType(MarkdownDocumentView), findsOneWidget);
  });

  testWidgets('the licenses list the credits of the sounds', (tester) async {
    registerSoundLicenses();
    await pumpAbout(tester);

    await tester.tap(_licenses);
    await settleLoading(tester);
    expect(find.byType(LicensesPage), findsOneWidget);
    expect(find.text('Sounds'), findsOneWidget);

    await tester.tap(find.text('KDE Ocean sound theme: phone-incoming-call'));
    await settleLoading(tester);
    expect(
      find.textContaining('Copyright 2023 Guilherme Marçal Silva.'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'https://creativecommons.org/licenses/by-sa/4.0/legalcode',
      ),
      findsOneWidget,
    );
  });

  testWidgets('the licenses list Rust crates apart from Dart packages', (
    tester,
  ) async {
    registerRustLicenses();
    LicenseRegistry.addLicense(
      () => Stream.value(
        const LicenseEntryWithLineBreaks(['tokio'], 'A Dart package'),
      ),
    );
    await pumpAbout(tester);

    await tester.tap(_licenses);
    await tester.pump();
    // The asset is decoded off the fake clock of the test.
    final loading = find.byType(CircularProgressIndicator, skipOffstage: false);
    while (loading.evaluate().isNotEmpty) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    final tokio = find.widgetWithText(ListTile, 'tokio');
    expect(find.text('Flutter and Dart packages'), findsOneWidget);
    await tester.tap(tokio.first);
    await settleLoading(tester);
    expect(find.text('A Dart package'), findsOneWidget);
    expect(find.textContaining('Tokio Contributors'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.widgetWithText(ListTile, 'tokio-util'),
      1000,
      maxScrolls: 100,
      scrollable: find.descendant(
        of: find.byType(LicensesPage),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.tap(tokio.last);
    await settleLoading(tester);

    expect(find.textContaining('Tokio Contributors'), findsWidgets);
    expect(find.text('A Dart package'), findsNothing);
  });
}
