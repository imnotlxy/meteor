import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/test_settings.dart';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final commands = <(String, Map<String, Object?>)>[];

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    commands.add((name, args));
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'probe_login_types' => jsonEncode({
          'homeserverUrl': 'https://matrix.example.org/',
          'supportsPassword': true,
          'supportsSso': false,
          'ssoOauthAwarePreferred': false,
          'ssoIdentityProviders': <Object>[],
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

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
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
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
    expect(native.commands.single.$1, 'probe_login_types');
    expect(native.commands.single.$2['serverNameOrUrl'], 'example.org');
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
    expect(native.commands.single.$1, 'login');
    expect(native.commands.single.$2, {
      'homeserverUrl': 'https://matrix.example.org/',
      'username': 'alice',
      'password': 'secret',
    });
  });
}
