import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/pin_pad.dart';

void main() {
  late List<String> completed;
  Completer<void>? checking;

  setUp(() {
    completed = [];
    checking = null;
  });

  Future<void> pumpPad(WidgetTester tester, {Widget? footer}) =>
      tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Center(
              child: PinPad(
                length: 4,
                footer: footer,
                onCompleted: (pin) async {
                  completed.add(pin);
                  await checking?.future;
                },
              ),
            ),
          ),
        ),
      );

  Future<void> tapDigits(WidgetTester tester, String digits) async {
    for (final digit in digits.split('')) {
      await tester.tap(find.byKey(ValueKey('pin-key-$digit')));
      await tester.pump();
    }
  }

  Finder progress(int entered) =>
      find.bySemanticsLabel('$entered of 4 digits entered');

  testWidgets('hands over the PIN with its last digit and starts again', (
    tester,
  ) async {
    await pumpPad(tester);

    await tapDigits(tester, '258');
    expect(completed, isEmpty);
    expect(progress(3), findsOneWidget);

    await tapDigits(tester, '0');
    await tester.pump();

    expect(completed, ['2580']);
    expect(progress(0), findsOneWidget);
  });

  testWidgets('never shows the digits that were entered', (tester) async {
    await pumpPad(tester);

    await tapDigits(tester, '77');

    expect(find.text('7'), findsOneWidget);
    expect(find.textContaining('77'), findsNothing);
  });

  testWidgets('takes back the last digit', (tester) async {
    await pumpPad(tester);

    await tapDigits(tester, '12');
    await tester.tap(find.byKey(const ValueKey('pin-delete')));
    await tester.pump();
    expect(progress(1), findsOneWidget);

    await tapDigits(tester, '345');
    await tester.pump();

    expect(completed, ['1345']);
  });

  testWidgets('names the delete key for screen readers', (tester) async {
    final semantics = tester.ensureSemantics();
    await pumpPad(tester);

    final deleteKey = find.bySemanticsLabel('Delete digit');
    expect(
      tester.getSemantics(deleteKey),
      isSemantics(isButton: true, hasEnabledState: true, isEnabled: false),
    );

    await tapDigits(tester, '12');
    expect(
      tester.getSemantics(deleteKey),
      isSemantics(
        isButton: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
      ),
    );
    tester.semantics.tap(find.semantics.byLabel('Delete digit'));
    await tester.pump();
    await tapDigits(tester, '345');
    expect(completed, ['1345']);
    semantics.dispose();
  });

  testWidgets('takes the PIN from the keyboard', (tester) async {
    await pumpPad(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.digit9, character: '9');
    await tester.sendKeyEvent(LogicalKeyboardKey.numpad8, character: '8');
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'a');
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: '1');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit7, character: '7');
    await tester.sendKeyEvent(LogicalKeyboardKey.digit6, character: '6');
    await tester.pump();

    expect(completed, ['9876']);
  });

  testWidgets('keeps the keyboard after a click on a key or the footer', (
    tester,
  ) async {
    await pumpPad(
      tester,
      footer: TextButton(onPressed: () {}, child: const Text('Footer')),
    );

    await tapDigits(tester, '1');
    await tester.tap(find.text('Footer'));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.digit2, character: '2');
    await tester.sendKeyEvent(LogicalKeyboardKey.digit3, character: '3');
    await tester.sendKeyEvent(LogicalKeyboardKey.digit4, character: '4');
    await tester.pump();

    expect(completed, ['1234']);
  });

  testWidgets('takes nothing while a PIN is being checked', (tester) async {
    checking = Completer<void>();
    await pumpPad(tester);

    await tapDigits(tester, '2580');
    await tapDigits(tester, '11');
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: '1');
    await tester.pump();
    expect(completed, ['2580']);
    expect(progress(4), findsOneWidget);

    checking!.complete();
    await tester.pump();
    expect(progress(0), findsOneWidget);

    await tapDigits(tester, '1111');
    expect(completed, ['2580', '1111']);
  });
}
