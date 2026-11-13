import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

Widget _app(AppSettingsController settings) => AppSettingsScope(
  controller: settings,
  child: const MaterialApp(
    locale: Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: appSupportedLocales,
    home: LoginPage(),
  ),
);

const _waitingAccount = AccountSummary(
  id: 'waiting',
  userId: '@me:example.org',
  homeserverUrl: 'https://matrix.example.org/',
  isActive: false,
  needsSignIn: true,
);

Widget _signInAgainApp(AppSettingsController settings) => AppSettingsScope(
  controller: settings,
  child: const MaterialApp(
    locale: Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: appSupportedLocales,
    home: LoginPage(signInAgainTo: _waitingAccount),
  ),
);

Finder _field(String label) => find.widgetWithText(TextFormField, label);

EditableText _editable(WidgetTester tester, String label) =>
    tester.widget<EditableText>(
      find.descendant(of: _field(label), matching: find.byType(EditableText)),
    );

Future<void> _submit(WidgetTester tester) async {
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pumpAndSettle();
}

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      responses: {
        'probe_login_types': {
          'homeserverUrl': 'https://matrix.example.org/',
          'supportsPassword': true,
          'supportsSso': false,
          'supportsOauth': false,
          'ssoOauthAwarePreferred': false,
          'ssoIdentityProviders': <Object>[],
          'supportsQrLogin': false,
          'qrLoginCanShow': false,
          'supportsRegistration': false,
        },
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('Enter submits the server, which the next login page '
      'remembers', (tester) async {
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(_app(settings));

    await tester.tap(_field('Server Name or URL'));
    await _submit(tester);
    expect(find.text('Please enter a server name or URL'), findsOneWidget);
    expect(native.commands, isEmpty);

    await tester.enterText(_field('Server Name or URL'), 'example.org');
    await tester.pump();
    expect(find.text('Please enter a server name or URL'), findsNothing);

    await tester.runAsync(() async {
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pump();
      await settings.pendingSave;
    });
    await tester.pumpAndSettle();
    expect(native.commands.single.name, 'probe_login_types');
    expect(native.commands.single.args['serverNameOrUrl'], 'example.org');
    expect(settings.lastLoginServer, 'example.org');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(_app(settings));
    expect(
      tester
          .widget<TextFormField>(_field('Server Name or URL'))
          .controller
          ?.text,
      'example.org',
    );
  });

  testWidgets('signing in again keeps to the server of the account', (
    tester,
  ) async {
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.runAsync(
      () => settings.setLastLoginServer('other.example.org'),
    );
    await tester.pumpWidget(_signInAgainApp(settings));

    final server = tester.widget<TextFormField>(_field('Server Name or URL'));
    expect(server.controller?.text, 'https://matrix.example.org/');
    expect(server.enabled, isFalse);
    expect(find.byIcon(Icons.lock_outline), findsOneWidget);

    await tester.tap(_field('Server Name or URL'), warnIfMissed: false);
    await tester.pump();
    tester.testTextInput.enterText('elsewhere.org');
    await tester.pump();
    expect(server.controller?.text, 'https://matrix.example.org/');
  });

  testWidgets('signing in again tells the hub which account it has to be', (
    tester,
  ) async {
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(_signInAgainApp(settings));
    await tester.runAsync(() async {
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await settings.pendingSave;
    });
    await tester.pumpAndSettle();

    final username = tester.widget<TextFormField>(_field('Username'));
    expect(username.controller?.text, 'me');
    await tester.enterText(_field('Password'), 'hunter2');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    expect(
      native.commands.singleWhere((c) => c.name == 'login').args,
      containsPair('expectedUserId', '@me:example.org'),
    );
    expect(
      native.commands.singleWhere((c) => c.name == 'probe_login_types').args,
      containsPair('serverNameOrUrl', 'https://matrix.example.org/'),
    );
  });

  testWidgets('a login that ends up in another account says which one to '
      'use, right on the form', (tester) async {
    native.responses['login'] = const NativeCommandResult(
      ok: false,
      error: 'This login is not @me:example.org',
      errorCode: 'wrongAccount',
      json: null,
      bytes: null,
    );
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(_signInAgainApp(settings));
    await tester.runAsync(() async {
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await settings.pendingSave;
    });
    await tester.pumpAndSettle();

    await tester.enterText(_field('Username'), 'someone-else');
    await tester.enterText(_field('Password'), 'hunter2');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(
      find.text(
        "This is a different account. "
        'Sign in as @me:example.org.',
      ),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
    expect(
      tester.widget<TextFormField>(_field('Username')).controller?.text,
      'someone-else',
    );
  });

  testWidgets('the password can be shown and Enter in it signs in', (
    tester,
  ) async {
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(_app(settings));
    await tester.enterText(_field('Server Name or URL'), 'example.org');
    await tester.runAsync(() async {
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await settings.pendingSave;
    });
    await tester.pumpAndSettle();
    native.commands.clear();

    EditableText passwordText() => tester.widget<EditableText>(
      find.descendant(
        of: _field('Password'),
        matching: find.byType(EditableText),
      ),
    );
    expect(passwordText().obscureText, isTrue);
    await tester.tap(find.byTooltip('Show password'));
    await tester.pump();
    expect(passwordText().obscureText, isFalse);
    await tester.tap(find.byTooltip('Hide password'));
    await tester.pump();
    expect(passwordText().obscureText, isTrue);

    await tester.enterText(_field('Username'), 'alice');
    await tester.pump();
    expect(find.text('Please enter your password'), findsNothing);
    await tester.enterText(_field('Password'), 'secret');
    // Success is navigated away from by the app root, so the button keeps
    // spinning here.
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(native.commands.single.name, 'login');
    expect(native.commands.single.args, {
      'homeserverUrl': 'https://matrix.example.org/',
      'username': 'alice',
      'password': 'secret',
    });
  });

  testWidgets('a server insisting on refresh tokens is explained in the form', (
    tester,
  ) async {
    native.responses['login'] = const NativeCommandResult(
      ok: false,
      error: 'The homeserver issued a refresh token for a password login',
      errorCode: 'refreshTokensRequired',
      json: null,
      bytes: null,
    );
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(_app(settings));
    await tester.enterText(_field('Server Name or URL'), 'example.org');
    await tester.runAsync(() async {
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await settings.pendingSave;
    });
    await tester.pumpAndSettle();

    await tester.enterText(_field('Username'), 'alice');
    await tester.enterText(_field('Password'), 'secret');
    await _submit(tester);

    expect(
      find.text(
        "This server requires refresh tokens, which Meteor doesn't support "
        'for password login yet.',
      ),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a server check that fails over several frames leaves the '
      'cursor where it was in the server field', (tester) async {
    native.responses['probe_login_types'] = const NativeCommandResult(
      ok: false,
      error: 'no such server',
      errorCode: 'serverNotFound',
      json: null,
      bytes: null,
    );
    final probing = native.gates['probe_login_types'] = Completer<void>();
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(_app(settings));
    await tester.enterText(_field('Server Name or URL'), 'exmaple.org');
    final server = _editable(tester, 'Server Name or URL').controller;
    server.selection = const TextSelection.collapsed(offset: 3);
    await tester.pump();

    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(native.commandNames, ['probe_login_types']);
    expect(_editable(tester, 'Server Name or URL').readOnly, isTrue);
    expect(_editable(tester, 'Server Name or URL').focusNode.hasFocus, isTrue);

    probing.complete();
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Could not find this server. Check the address and your network '
        'connection',
      ),
      findsOneWidget,
    );
    final field = _editable(tester, 'Server Name or URL');
    expect(field.readOnly, isFalse);
    expect(field.focusNode.hasFocus, isTrue);
    expect(server.text, 'exmaple.org');
    expect(server.selection, const TextSelection.collapsed(offset: 3));
  });

  testWidgets('a password login that fails over several frames leaves the '
      'cursor where it was in the password field', (tester) async {
    native.responses['login'] = const NativeCommandResult(
      ok: false,
      error: 'wrong password',
      errorCode: 'incorrectPassword',
      json: null,
      bytes: null,
    );
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(_app(settings));
    await tester.enterText(_field('Server Name or URL'), 'example.org');
    await tester.runAsync(() async {
      await tester.tap(find.text('Continue'));
      await tester.pump();
      await settings.pendingSave;
    });
    await tester.pumpAndSettle();

    await tester.enterText(_field('Username'), 'alice');
    await tester.enterText(_field('Password'), 'hunter2');
    final password = _editable(tester, 'Password').controller;
    password.selection = const TextSelection.collapsed(offset: 4);
    await tester.pump();
    final signingIn = native.gates['login'] = Completer<void>();

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(native.commandNames.last, 'login');
    expect(_editable(tester, 'Username').readOnly, isTrue);
    expect(_editable(tester, 'Password').readOnly, isTrue);
    expect(_editable(tester, 'Password').focusNode.hasFocus, isTrue);

    signingIn.complete();
    await tester.pumpAndSettle();
    expect(find.text('Incorrect username or password'), findsOneWidget);
    final field = _editable(tester, 'Password');
    expect(field.readOnly, isFalse);
    expect(field.focusNode.hasFocus, isTrue);
    expect(password.text, 'hunter2');
    expect(password.selection, const TextSelection.collapsed(offset: 4));
  });
}
