import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/identity_reset_dialog.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/app_harness.dart';
import '../support/fake_native.dart';

NativeCommandResult _ok(Object? value) => commandAnswer(value);

final _serverError = commandFailure(
  'Failed to reset the encryption identity: 500',
  'server',
);

class _FakeNative extends FakeNative {
  _FakeNative();

  final passwords = <String>[];

  /// Holds the answer of a command back, by its name.
  final held = <String, Completer<void>>{};

  /// Answers to the next commands of each name, in order.
  final answers = <String, List<NativeCommandResult>>{};

  /// Created by the widget's first wait so that it completes inside the
  /// test's fake async zone.
  Completer<NativeCommandResult>? _approval;

  Completer<NativeCommandResult> get approval =>
      _approval ??= Completer<NativeCommandResult>();

  @override
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    if (name == 'submit_identity_reset_password') {
      passwords.add(args['password']! as String);
    }
    await held[name]?.future;
    if (name == 'await_identity_reset_approval') return approval.future;
    if (name == 'cancel_identity_reset' && !approval.isCompleted) {
      approval.complete(_ok({'kind': 'cancelled'}));
    }
    final queued = answers[name];
    if (queued != null && queued.isNotEmpty) return queued.removeAt(0);
    return _ok(null);
  }
}

const _retry = 'retry_identity_reset_approval';

final _approvalRequired = _ok({
  'kind': 'oauthApprovalRequired',
  'approvalUrl': 'https://auth.localhost/approve',
});

final _openedUrls = <Uri>[];
var _browserOpens = true;

NativeCommandResult _approvalAt(String url) =>
    _ok({'kind': 'oauthApprovalRequired', 'approvalUrl': url});

Widget _app() => testApp(
  locale: const Locale('en'),
  home: Builder(
    builder: (context) => Scaffold(
      body: TextButton(
        onPressed: () => IdentityResetDialog.show(
          context,
          openUrl: (url) async {
            _openedUrls.add(url);
            return _browserOpens;
          },
        ),
        child: const Text('open'),
      ),
    ),
  ),
);

Finder get _dialog => find.byType(AlertDialog);
Finder _inDialog(Finder finder) =>
    find.descendant(of: _dialog, matching: finder);
Finder get _understoodBox =>
    find.byKey(const ValueKey('identity-reset-understood'));
Finder get _confirmButton =>
    find.byKey(const ValueKey('identity-reset-confirm'));
Finder get _passwordField =>
    find.byKey(const ValueKey('identity-reset-password'));
Finder get _approvalSite =>
    find.byKey(const ValueKey('identity-reset-approval-site'));
Finder get _openApproval =>
    find.byKey(const ValueKey('identity-reset-open-approval'));

/// The browser approval shows a spinner that never settles, so its tests
/// pass `settle: false`.
Future<void> _openAndConfirm(WidgetTester tester, {bool settle = true}) async {
  await tester.pumpWidget(_app());
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  await tester.ensureVisible(_understoodBox);
  await tester.tap(_understoodBox);
  await tester.pump();
  await tester.tap(_confirmButton);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
}

Future<void> _submitPassword(WidgetTester tester, String password) async {
  await tester.enterText(_passwordField, password);
  await tester.pump();
  await tester.tap(_inDialog(find.widgetWithText(FilledButton, 'Reset')));
  await tester.pumpAndSettle();
}

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
    _openedUrls.clear();
    _browserOpens = true;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  group('when the session ends, for another account to come in front', () {
    int cancels() => native.commandNames
        .where((name) => name == 'cancel_identity_reset')
        .length;

    testWidgets('a dialog that waits for the password gives the reset up '
        'as it goes, and nothing is left unhandled', (tester) async {
      native.answers['start_identity_reset'] = [
        _ok({'kind': 'passwordRequired', 'passwordRejected': false}),
      ];
      await _openAndConfirm(tester);
      expect(find.text('Confirm your password'), findsOneWidget);

      AccountScope.endForTesting();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();

      expect(cancels(), 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Cancel and asking again leave nothing unhandled either', (
      tester,
    ) async {
      native.answers['start_identity_reset'] = [_approvalRequired];
      await _openAndConfirm(tester, settle: false);
      expect(_openApproval, findsOneWidget);

      AccountScope.endForTesting();
      await tester.tap(_inDialog(find.text("I've approved")));
      await tester.pump();
      expect(native.commandNames, contains(_retry));
      await tester.tap(_inDialog(find.text('Cancel')));
      await tester.pump();
      await tester.pump();

      expect(cancels(), 1);
      expect(tester.takeException(), isNull);
      expect(find.textContaining('signed out'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('a reset that came to ask for the password meanwhile is '
        'given up, and the dialog asks for none', (tester) async {
      native.answers['start_identity_reset'] = [
        _ok({'kind': 'passwordRequired', 'passwordRejected': false}),
      ];
      final started = native.held['start_identity_reset'] = Completer<void>();
      await _openAndConfirm(tester, settle: false);
      expect(cancels(), 0);

      AccountScope.endForTesting();
      started.complete();
      await tester.pump();
      await tester.pump();

      expect(cancels(), 1);
      expect(find.text('Confirm your password'), findsNothing);
      expect(find.textContaining('signed out'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      expect(cancels(), 1);
    });
  });

  testWidgets('the reset only starts once the consequences are acknowledged', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Your contacts will see that your identity changed and will need to '
        'verify you again.',
      ),
      findsOneWidget,
    );
    expect(find.text('Keys already on this device are kept.'), findsOneWidget);
    expect(tester.widget<FilledButton>(_confirmButton).onPressed, isNull);
    await tester.tap(_confirmButton);
    await tester.pump();
    expect(native.commandNames, isEmpty);

    await tester.ensureVisible(_understoodBox);
    await tester.tap(_understoodBox);
    await tester.pump();
    expect(tester.widget<FilledButton>(_confirmButton).onPressed, isNotNull);
  });

  testWidgets(
    'a rejected password is reported in the field and can be entered again, '
    'then a new recovery key is set up',
    (tester) async {
      native.answers['start_identity_reset'] = [
        _ok({'kind': 'passwordRequired', 'passwordRejected': false}),
      ];
      native.answers['submit_identity_reset_password'] = [
        _ok({'kind': 'passwordRequired', 'passwordRejected': true}),
        _ok({'kind': 'done'}),
      ];
      native.answers['enable_backup'] = [_ok('EsTc new recovery key')];

      await _openAndConfirm(tester);
      expect(find.text('Confirm your password'), findsOneWidget);

      await _submitPassword(tester, 'wrong');
      expect(find.text('Incorrect password. Try again.'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      await _submitPassword(tester, 'right');
      expect(native.passwords, ['wrong', 'right']);
      expect(find.text('Encryption identity reset'), findsOneWidget);

      await tester.tap(
        find.widgetWithText(FilledButton, 'Set up recovery key'),
      );
      await tester.pumpAndSettle();
      expect(native.commandNames, contains('enable_backup'));
      expect(find.text('EsTc new recovery key'), findsNothing);
      await tester.tap(_inDialog(find.byTooltip('Show recovery key')));
      await tester.pump();
      expect(find.text('EsTc new recovery key'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('EsTc new recovery key'), findsOneWidget);

      await tester.tap(_inDialog(find.text("I've saved it")));
      await tester.pumpAndSettle();
      expect(_dialog, findsNothing);
    },
  );

  testWidgets('the back button leaves a browser approval like Cancel', (
    tester,
  ) async {
    native.answers['start_identity_reset'] = [_approvalRequired];

    await _openAndConfirm(tester, settle: false);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(native.commandNames, contains('cancel_identity_reset'));
    expect(_dialog, findsNothing);
  });

  testWidgets(
    'a browser approval waits for the approval and can be cancelled',
    (tester) async {
      native.answers['start_identity_reset'] = [_approvalRequired];

      await _openAndConfirm(tester, settle: false);
      expect(find.text('Approve in your browser'), findsOneWidget);
      expect(_inDialog(find.byType(CircularProgressIndicator)), findsOneWidget);
      expect(native.commandNames, contains('await_identity_reset_approval'));

      await tester.tap(_inDialog(find.text('Cancel')));
      await tester.pumpAndSettle();
      expect(native.commandNames, contains('cancel_identity_reset'));
      expect(_dialog, findsNothing);
    },
  );

  testWidgets(
    'the approval page opens only when asked, after its site is shown',
    (tester) async {
      native.answers['start_identity_reset'] = [
        _approvalAt('https://auth.localhost:8443/account/?action=reset'),
      ];

      await _openAndConfirm(tester, settle: false);
      expect(_openedUrls, isEmpty);
      expect(
        tester.widget<SelectableText>(_approvalSite).data,
        'https://auth.localhost:8443',
      );

      await tester.tap(_openApproval);
      await tester.pump();
      expect(_openedUrls, [
        Uri.parse('https://auth.localhost:8443/account/?action=reset'),
      ]);
    },
  );

  testWidgets('a browser that does not open is told in the dialog', (
    tester,
  ) async {
    _browserOpens = false;
    native.answers['start_identity_reset'] = [_approvalRequired];

    await _openAndConfirm(tester, settle: false);
    expect(find.text('Could not open the browser.'), findsNothing);

    await tester.tap(_openApproval);
    await tester.pump();
    expect(find.text('Could not open the browser.'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  for (final url in [
    'http://auth.localhost/approve',
    'javascript:alert(1)',
    'file:///etc/passwd',
    'https:///approve',
    'auth.localhost/approve',
    'https://[::1',
  ]) {
    testWidgets('an approval link like $url is refused and never opened', (
      tester,
    ) async {
      native.answers['start_identity_reset'] = [
        _approvalAt(url),
        _ok({'kind': 'done'}),
      ];

      await _openAndConfirm(tester);
      expect(_openedUrls, isEmpty);
      expect(
        native.commandNames,
        isNot(contains('await_identity_reset_approval')),
      );
      expect(native.commandNames, contains('cancel_identity_reset'));
      expect(
        _inDialog(find.textContaining('not a secure HTTPS address')),
        findsOneWidget,
      );
      expect(_openApproval, findsNothing);
      expect(find.byType(SnackBar), findsNothing);

      await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
      await tester.pumpAndSettle();
      expect(find.text('Encryption identity reset'), findsOneWidget);
    });
  }

  test('only HTTPS pages on a named host are approval pages', () {
    expect(
      approvalPage('https://auth.localhost/approve'),
      Uri.parse('https://auth.localhost/approve'),
    );
    expect(approvalPage('HTTPS://auth.localhost/')?.scheme, 'https');
    expect(approvalPage('http://auth.localhost/approve'), isNull);
    expect(approvalPage('https:///approve'), isNull);
    expect(approvalPage('intent://auth.localhost/#Intent;end'), isNull);
    expect(approvalPage(''), isNull);
  });

  testWidgets(
    'coming back from the browser asks the homeserver again at once',
    (tester) async {
      native.answers['start_identity_reset'] = [_approvalRequired];

      await _openAndConfirm(tester, settle: false);
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      expect(native.commandNames, isNot(contains(_retry)));

      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      expect(native.commandNames.where((name) => name == _retry), hasLength(1));

      native.approval.complete(_ok({'kind': 'done'}));
      await tester.pumpAndSettle();
      expect(find.text('Encryption identity reset'), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(native.commandNames.where((name) => name == _retry), hasLength(1));
    },
  );

  testWidgets('telling the dialog the reset was approved asks again', (
    tester,
  ) async {
    native.answers['start_identity_reset'] = [_approvalRequired];

    await _openAndConfirm(tester, settle: false);
    await tester.tap(_inDialog(find.text("I've approved")));
    await tester.pump();
    expect(native.commandNames, contains(_retry));
    expect(find.text('Approve in your browser'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);

    native.approval.complete(_ok({'kind': 'done'}));
    await tester.pumpAndSettle();
    expect(find.text('Encryption identity reset'), findsOneWidget);
  });

  testWidgets('an approval in the browser finishes the reset', (tester) async {
    native.answers['start_identity_reset'] = [
      _ok({
        'kind': 'oauthApprovalRequired',
        'approvalUrl': 'https://auth.localhost/approve',
      }),
    ];

    await _openAndConfirm(tester, settle: false);
    native.approval.complete(_ok({'kind': 'done'}));
    await tester.pumpAndSettle();

    expect(find.text('Encryption identity reset'), findsOneWidget);
    expect(find.text('Set up recovery key'), findsOneWidget);
  });

  testWidgets('a failure is shown in the dialog and the reset can start over', (
    tester,
  ) async {
    native.answers['start_identity_reset'] = [
      _serverError,
      _ok({'kind': 'done'}),
    ];

    await _openAndConfirm(tester);
    expect(
      _inDialog(find.textContaining('Could not reset the encryption identity')),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.widgetWithText(FilledButton, 'Retry'));
    await tester.pumpAndSettle();
    expect(
      native.commandNames.where((name) => name == 'start_identity_reset'),
      hasLength(2),
    );
    expect(find.text('Encryption identity reset'), findsOneWidget);
  });
}
