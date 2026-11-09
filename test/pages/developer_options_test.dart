import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/sign_out.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

final _developerOptions = find.widgetWithText(ListTile, 'Developer options');
final _about = find.widgetWithText(ListTile, 'About');
final _moreErrors = find.widgetWithText(
  SwitchListTile,
  'Show more error messages',
);

void main() {
  late AppSettingsController settings;
  late SignOutController signOut;

  setUp(() {
    MeteorNative.instanceForTesting = FakeNative(
      responses: {
        'account_info': {'matrixId': '@me:example.org', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
      },
    );
    signOut = SignOutController(
      removePusher: () async {},
      discardPushRegistration: () async {},
    )..start();
  });

  tearDown(() {
    signOut.dispose();
    AccountInfoStore.instance.clear();
    MeteorNative.instanceForTesting = null;
  });

  Future<void> pumpPage(WidgetTester tester, Widget page) async {
    tester.view.physicalSize = const Size(600, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.runAsync(settings.load);
    await tester.pumpWidget(
      SignOutScope(
        controller: signOut,
        child: AppSettingsScope(
          controller: settings,
          child: MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: page,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tapAbout(WidgetTester tester, int times) async {
    for (var tap = 0; tap < times; tap++) {
      await tester.tap(_about);
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  testWidgets('settings show no developer options until turned on', (
    tester,
  ) async {
    await pumpPage(tester, const SettingsPage());

    expect(_developerOptions, findsNothing);
    await tapAbout(tester, developerOptionsTaps - 1);
    expect(_developerOptions, findsNothing);
    expect(settings.developerOptionsEnabled, isFalse);

    await tapAbout(tester, 1);
    expect(_developerOptions, findsOneWidget);
    expect(settings.developerOptionsEnabled, isTrue);
  });

  testWidgets('general settings no longer hold the error messages switch', (
    tester,
  ) async {
    await pumpPage(tester, generalSettingsPageForTesting());

    expect(find.text('Send typing notifications'), findsOneWidget);
    expect(_moreErrors, findsNothing);
  });

  testWidgets('the page holds the error messages switch', (tester) async {
    await pumpPage(tester, const SettingsPage());
    await tapAbout(tester, developerOptionsTaps);
    await tester.tap(_developerOptions);
    await tester.pumpAndSettle();

    await tester.tap(_moreErrors);
    await tester.pump();

    expect(settings.showMoreErrorMessages, isTrue);
  });

  testWidgets('turning them off hides the page and what it holds', (
    tester,
  ) async {
    await pumpPage(tester, const SettingsPage());
    await tapAbout(tester, developerOptionsTaps);
    await tester.tap(_developerOptions);
    await tester.pumpAndSettle();
    await tester.tap(_moreErrors);
    await tester.pump();

    await tester.tap(
      find.widgetWithText(SwitchListTile, 'Use developer options'),
    );
    await tester.pumpAndSettle();

    expect(settings.developerOptionsEnabled, isFalse);
    expect(settings.showMoreErrorMessages, isFalse);
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(_moreErrors, findsNothing);
    expect(_developerOptions, findsNothing);
  });
}
