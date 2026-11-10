import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/sign_out.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

final _logoutEntry = find.widgetWithText(ListTile, 'Logout');

void main() {
  late FakeNative native;
  late SignOutController signOut;

  setUp(() {
    native = FakeNative(
      responses: {
        'account_info': {'matrixId': '@me:example.org', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
        'list_accounts': {'accounts': <Object>[]},
      },
    );
    MeteorNative.instanceForTesting = native;
    signOut = SignOutController(
      removePusher: () async {},
      discardPushRegistration: () async {},
    )..start();
  });

  tearDown(() {
    signOut.dispose();
    AccountInfoStore.instance.clear();
    AccountsStore.instance.accountsForTesting = const [];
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
            home: const SettingsPage(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('tapping again while the accounts are listed asks once', (
    tester,
  ) async {
    await pumpPage(tester);
    final listing = native.gates['list_accounts'] = Completer<void>();

    await tester.tap(_logoutEntry);
    await tester.pump();
    await tester.tap(_logoutEntry);
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing);

    listing.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('asks again after the question was turned down', (tester) async {
    await pumpPage(tester);

    await tester.tap(_logoutEntry);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(_logoutEntry);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(native.commandNames, isNot(contains('logout')));
  });
}
