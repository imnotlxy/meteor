import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/account_page.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/sign_out.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

final _accountEntry = find.widgetWithText(ListTile, 'Account');

void main() {
  late FakeNative native;
  late List<Uri> opened;
  late SignOutController signOut;

  setUp(() {
    native = FakeNative(
      responses: {
        'account_info': {'matrixId': '@me:example.org', 'displayName': 'Me'},
        'user_presences': <Object>[],
      },
    );
    MeteorNative.instanceForTesting = native;
    opened = [];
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

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      SignOutScope(
        controller: signOut,
        child: AppSettingsScope(
          controller: settings,
          child: MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: SettingsPage(
              openInBrowser: (url) async {
                opened.add(url);
                return true;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a password account opens its forms', (tester) async {
    native.responses['account_management'] = {'isExternal': false};
    await pumpPage(tester);

    await tester.tap(_accountEntry);
    await tester.pumpAndSettle();

    expect(find.byType(AccountPage), findsOneWidget);
    expect(opened, isEmpty);
  });

  testWidgets('an OAuth account opens the page of its server instead', (
    tester,
  ) async {
    native.responses['account_management'] = {
      'isExternal': true,
      'url': 'https://auth.example.org/account',
    };
    await pumpPage(tester);

    expect(_accountEntry, findsNothing);
    await tester.tap(find.text('Manage account'));
    await tester.pumpAndSettle();

    expect(find.byType(AccountPage), findsNothing);
    expect(opened, [Uri.parse('https://auth.example.org/account')]);
  });

  testWidgets('an OAuth account whose server names no page has no entry', (
    tester,
  ) async {
    native.responses['account_management'] = {'isExternal': true};
    await pumpPage(tester);

    expect(_accountEntry, findsNothing);
    expect(find.text('Manage account'), findsNothing);
  });

  testWidgets('a tap before the answer arrived still respects it', (
    tester,
  ) async {
    native.responses['account_management'] = {
      'isExternal': true,
      'url': 'https://auth.example.org/account',
    };
    final answer = native.gates['account_management'] = Completer();
    await pumpPage(tester);

    await tester.tap(_accountEntry);
    await tester.pump();
    answer.complete();
    await tester.pumpAndSettle();

    expect(find.byType(AccountPage), findsNothing);
    expect(opened, [Uri.parse('https://auth.example.org/account')]);
  });
}
