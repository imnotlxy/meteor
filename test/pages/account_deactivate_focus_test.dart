import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/account_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';
import '../support/app_harness.dart';

void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      responses: {
        'account_info': {'matrixId': '@me:example.org', 'displayName': 'Me'},
        'deactivate_account': commandFailure(
          'Failed to deactivate the account: 500',
          'server',
        ),
      },
    );
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() {
    AccountInfoStore.instance.clear();
    MeteorNative.instanceForTesting = null;
  });

  for (final submitWith in ['the done action', 'the button']) {
    testWidgets(
      'a failed deactivation submitted with $submitWith leaves the password field focused',
      (tester) async {
        useViewSize(tester, const Size(600, 1600));
        await pumpApp(tester, const AccountPage(), locale: const Locale('en'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.ancestor(
            of: find.text('Deactivate account'),
            matching: find.byWidgetPredicate(
              (widget) => widget is FilledButton,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final dialog = find.byType(AlertDialog);
        final fields = find.descendant(
          of: dialog,
          matching: find.byType(TextField),
        );
        await tester.enterText(fields.first, '@me:example.org');
        await tester.enterText(fields.last, 'wrong password');
        native.gates['deactivate_account'] = Completer<void>();
        if (submitWith == 'the button') {
          await tester.pump();
          await tester.tap(
            find.descendant(of: dialog, matching: find.text('Deactivate')),
          );
        } else {
          await tester.testTextInput.receiveAction(TextInputAction.done);
        }
        await tester.pump();
        final passwordFocus = tester
            .widget<EditableText>(
              find.descendant(
                of: fields.last,
                matching: find.byType(EditableText),
              ),
            )
            .focusNode;

        native.gates.remove('deactivate_account')!.complete();
        await tester.pumpAndSettle();

        expect(native.commandNames, contains('deactivate_account'));
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(passwordFocus.hasPrimaryFocus, isTrue);
      },
    );
  }
}
