import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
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

Finder _field(String label) => find.widgetWithText(TextFormField, label);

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
          'ssoOauthAwarePreferred': false,
          'ssoIdentityProviders': <Object>[],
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
}
