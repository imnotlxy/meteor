import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/account_switcher.dart';
import 'package:meteor/widgets/avatar.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

Map<String, Object?> _account(
  String id,
  String userId,
  String? displayName, {
  bool isActive = false,
}) => {
  'id': id,
  'userId': userId,
  'homeserverUrl': 'http://localhost:8008/',
  'displayName': displayName,
  'avatarUrl': null,
  'avatarPath': null,
  'isActive': isActive,
};

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative();
    native.responses['list_accounts'] = {
      'accounts': [
        _account('first', '@alice:example.org', 'Alice', isActive: true),
        _account('second', '@bob:example.net', 'Bob'),
        _account('third', '@carol:example.com', null),
      ],
    };
    MeteorNative.instanceForTesting = native;
    Avatar.fetcherForTesting = ({
      required roomId,
      required avatarUrl,
      required width,
      required height,
    }) async => null;
    AccountInfoStore.instance.clear();
  });

  tearDown(() {
    AccountsStore.instance.accountsForTesting = const [];
    MeteorNative.instanceForTesting = null;
  });

  Future<void> pumpSwitcherButton(WidgetTester tester, {double width = 400}) {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    return tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            appBar: AppBar(actions: const [AccountSwitcherButton()]),
          ),
        ),
      ),
    );
  }

  Future<void> openSwitcher(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Switch account'));
    await tester.pumpAndSettle();
  }

  testWidgets('lists the running account apart from the others', (
    tester,
  ) async {
    await pumpSwitcherButton(tester);
    await openSwitcher(tester);

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(
      find.descendant(of: find.byType(Card), matching: find.text('Alice')),
      findsOneWidget,
    );
    expect(find.text('Other accounts'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Bob'), findsOneWidget);
    // An account that never recorded a name goes by its user ID.
    expect(find.widgetWithText(ListTile, '@carol:example.com'), findsWidgets);
  });

  testWidgets('opens as a dialog in a wide window', (tester) async {
    await pumpSwitcherButton(tester, width: 1200);
    await openSwitcher(tester);

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
  });

  testWidgets('switches to the account tapped', (tester) async {
    await pumpSwitcherButton(tester);
    await openSwitcher(tester);

    await tester.tap(find.widgetWithText(ListTile, 'Bob'));
    await tester.pumpAndSettle();

    expect(native.argsOf('switch_account'), [
      {'accountId': 'second'},
    ]);
    expect(find.byType(BottomSheet), findsNothing);
  });

  testWidgets('adds an account through the login page', (tester) async {
    await pumpSwitcherButton(tester);
    await openSwitcher(tester);

    await tester.tap(find.text('Add account'));
    await tester.pumpAndSettle();

    expect(find.byType(LoginPage), findsOneWidget);
    expect(find.text('Sign in to another Matrix account'), findsOneWidget);
    expect(find.byType(BackButton), findsOneWidget);
    expect(native.commandNames, isNot(contains('switch_account')));
  });
}
