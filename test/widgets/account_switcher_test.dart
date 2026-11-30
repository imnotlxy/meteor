import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/models/composer_draft.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/composer_drafts.dart';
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
  bool needsSignIn = false,
  int unreadCount = 0,
  int unreadMentionsCount = 0,
}) => {
  'id': id,
  'userId': userId,
  'homeserverUrl': 'http://localhost:8008/',
  'displayName': displayName,
  'avatarUrl': null,
  'avatarPath': null,
  'isActive': isActive,
  'needsSignIn': needsSignIn,
  'unreadCount': unreadCount,
  'unreadMentionsCount': unreadMentionsCount,
};

const _unreadDot = ValueKey('accountSwitcherUnreadDot');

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
    Avatar.fetcherForTesting = null;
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

  testWidgets('shows what waits in another account, on the button and in the '
      'list', (tester) async {
    await pumpSwitcherButton(tester);
    expect(find.byKey(_unreadDot), findsNothing);

    native.responses['list_accounts'] = {
      'accounts': [
        _account(
          'first',
          '@alice:example.org',
          'Alice',
          isActive: true,
          unreadCount: 9,
        ),
        _account('second', '@bob:example.net', 'Bob', unreadCount: 120),
      ],
    };
    await AccountsStore.instance.refresh();
    await tester.pump();

    expect(find.byKey(_unreadDot), findsOneWidget);
    await tester.tap(find.byType(AccountSwitcherButton));
    await tester.pumpAndSettle();
    expect(find.text('99+'), findsOneWidget);
    expect(find.text('9'), findsNothing, reason: 'the room list shows those');
  });

  testWidgets('a mention in another account shows as such', (tester) async {
    native.responses['list_accounts'] = {
      'accounts': [
        _account('first', '@alice:example.org', 'Alice', isActive: true),
        _account(
          'second',
          '@bob:example.net',
          'Bob',
          unreadCount: 3,
          unreadMentionsCount: 1,
        ),
      ],
    };
    await pumpSwitcherButton(tester);

    await tester.tap(find.byType(AccountSwitcherButton));
    await tester.pumpAndSettle();

    expect(find.text('@'), findsOneWidget);
    expect(find.text('3'), findsNothing);
  });

  testWidgets('an account that needs a login shows no count', (tester) async {
    native.responses['list_accounts'] = {
      'accounts': [
        _account('first', '@alice:example.org', 'Alice', isActive: true),
        _account(
          'second',
          '@bob:example.net',
          'Bob',
          needsSignIn: true,
          unreadCount: 3,
        ),
      ],
    };
    await pumpSwitcherButton(tester);
    await AccountsStore.instance.refresh();
    await tester.pump();
    expect(AccountsStore.instance.value, hasLength(2));
    expect(find.byKey(_unreadDot), findsNothing);

    await tester.tap(find.byType(AccountSwitcherButton));
    await tester.pumpAndSettle();

    expect(find.text('3'), findsNothing);
  });

  testWidgets('what waits in the account in front is no reason for the dot', (
    tester,
  ) async {
    native.responses['list_accounts'] = {
      'accounts': [
        _account(
          'first',
          '@alice:example.org',
          'Alice',
          isActive: true,
          unreadCount: 4,
        ),
        _account('second', '@bob:example.net', 'Bob'),
      ],
    };
    await pumpSwitcherButton(tester);
    await AccountsStore.instance.refresh();
    await tester.pump();

    expect(AccountsStore.instance.value, hasLength(2));
    expect(find.byKey(_unreadDot), findsNothing);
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

  void lastAccountNeedsSignIn() {
    native.responses['list_accounts'] = {
      'accounts': [
        _account('first', '@alice:example.org', 'Alice', isActive: true),
        _account('second', '@bob:example.net', 'Bob', needsSignIn: true),
      ],
    };
  }

  testWidgets('an account that lost its session leads to a new login', (
    tester,
  ) async {
    lastAccountNeedsSignIn();
    await pumpSwitcherButton(tester);
    await openSwitcher(tester);
    expect(find.text('Needs to sign in again'), findsOneWidget);

    await tester.tap(find.widgetWithText(ListTile, 'Bob'));
    await tester.pumpAndSettle();

    expect(native.argsOf('switch_account'), isEmpty);
    expect(find.text('Sign in again as @bob:example.net'), findsOneWidget);
    expect(
      find.widgetWithText(TextFormField, 'http://localhost:8008/'),
      findsOneWidget,
    );
  });

  testWidgets('a switch that finds the session lost leads to a new login', (
    tester,
  ) async {
    native.responses['switch_account'] = const NativeCommandResult(
      ok: false,
      error: 'store damaged',
      errorCode: 'needsSignIn',
      json: null,
      bytes: null,
    );
    await pumpSwitcherButton(tester);
    await openSwitcher(tester);

    await tester.tap(find.widgetWithText(ListTile, 'Bob'));
    await tester.pumpAndSettle();

    expect(find.text('Sign in again as @bob:example.net'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('removes an account that lost its session once confirmed', (
    tester,
  ) async {
    lastAccountNeedsSignIn();
    await pumpSwitcherButton(tester);
    await openSwitcher(tester);

    await tester.tap(find.byTooltip('Remove account'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(native.argsOf('remove_account'), isEmpty);

    await openSwitcher(tester);
    await tester.tap(find.byTooltip('Remove account'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await tester.pumpAndSettle();

    expect(native.argsOf('remove_account'), [
      {'accountId': 'second'},
    ]);
  });

  testWidgets('an account that can start offers no removal', (tester) async {
    await pumpSwitcherButton(tester);
    await openSwitcher(tester);

    expect(find.byTooltip('Remove account'), findsNothing);
    expect(find.text('Needs to sign in again'), findsNothing);
  });

  testWidgets('stores what was just typed before the switch', (tester) async {
    await pumpSwitcherButton(tester);
    final attachment = ComposerDraftRegistry.instance.attach('!room:x', null);
    addTearDown(ComposerDraftRegistry.instance.clear);
    await tester.pumpAndSettle();
    attachment.controller.updateShown(
      const ComposerDraft(plainText: 'typed just now'),
    );

    await openSwitcher(tester);
    await tester.tap(find.widgetWithText(ListTile, 'Bob'));
    await tester.pumpAndSettle();

    final commands = native.commandNames.toList();
    expect(commands, contains('save_composer_draft'));
    expect(
      commands.indexOf('save_composer_draft'),
      lessThan(commands.indexOf('switch_account')),
    );
  });

  testWidgets('stores what was just typed before adding an account', (
    tester,
  ) async {
    await pumpSwitcherButton(tester);
    final attachment = ComposerDraftRegistry.instance.attach('!room:x', null);
    addTearDown(ComposerDraftRegistry.instance.clear);
    await tester.pumpAndSettle();
    attachment.controller.updateShown(
      const ComposerDraft(plainText: 'typed just now'),
    );

    await openSwitcher(tester);
    await tester.tap(find.text('Add account'));
    await tester.pump();

    expect(native.commandNames, contains('save_composer_draft'));
    await tester.pumpAndSettle();
  });

  group('on the login page', () {
    Future<void> pumpLoginPage(
      WidgetTester tester, {
      bool isAddingAccount = false,
    }) {
      final settings = createTestSettings();
      addTearDown(settings.dispose);
      return tester.pumpWidget(
        AppSettingsScope(
          controller: settings,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: LoginPage(isAddingAccount: isAddingAccount),
          ),
        ),
      );
    }

    testWidgets('accounts that could not start stay within reach', (
      tester,
    ) async {
      await AccountsStore.instance.refresh();
      await pumpLoginPage(tester);
      await tester.pumpAndSettle();

      expect(find.text('Signed-in accounts'), findsOneWidget);
      await tester.ensureVisible(find.widgetWithText(ListTile, 'Bob'));
      await tester.tap(find.widgetWithText(ListTile, 'Bob'));
      await tester.pumpAndSettle();

      expect(native.argsOf('switch_account'), [
        {'accountId': 'second'},
      ]);
    });

    testWidgets('are left out while adding an account', (tester) async {
      await AccountsStore.instance.refresh();
      await pumpLoginPage(tester, isAddingAccount: true);
      await tester.pumpAndSettle();

      expect(find.text('Signed-in accounts'), findsNothing);
    });

    testWidgets('show nothing with no account signed in', (tester) async {
      await pumpLoginPage(tester);
      await tester.pumpAndSettle();

      expect(find.text('Signed-in accounts'), findsNothing);
    });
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
