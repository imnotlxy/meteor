import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/app_lock/pin_pad.dart';

void main() {
  late List<String> completed;
  Completer<void>? checking;
  late bool takesPin;

  setUp(() {
    completed = [];
    checking = null;
    takesPin = true;
  });

  Future<void> pumpPad(
    WidgetTester tester, {
    Widget? footer,
    bool reducedMotion = false,
  }) => tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: reducedMotion),
        child: child!,
      ),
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
              return takesPin;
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

  group('motion', () {
    final dots = find.byWidgetPredicate(
      (widget) =>
          widget is Container &&
          widget.decoration is BoxDecoration &&
          (widget.decoration! as BoxDecoration).shape == BoxShape.circle,
    );

    double dotScale(WidgetTester tester, int index) => tester
        .widget<Transform>(
          find
              .ancestor(of: dots.at(index), matching: find.byType(Transform))
              .first,
        )
        .transform
        .entry(0, 0);

    Color? dotFill(WidgetTester tester, int index) =>
        (tester.widget<Container>(dots.at(index)).decoration! as BoxDecoration)
            .color;

    double dotsLeft(WidgetTester tester) => tester.getTopLeft(dots.first).dx;

    testWidgets('a dot fills as it grows to its size over a short step', (
      tester,
    ) async {
      await pumpPad(tester);
      final primary = Theme.of(tester.element(find.byType(PinPad)))
          .colorScheme
          .primary;

      await tester.tap(find.byKey(const ValueKey('pin-key-1')));
      await tester.pump();
      expect(dotScale(tester, 0), closeTo(0.8, 0.001));
      expect(dotFill(tester, 0)!.a, 0);

      await tester.pump(const Duration(milliseconds: 50));
      final half = Easing.emphasizedDecelerate.transform(0.5);
      expect(dotScale(tester, 0), closeTo(0.8 + 0.2 * half, 0.001));
      expect(dotFill(tester, 0)!.a, closeTo(primary.a * half, 0.01));
      expect(dotScale(tester, 1), 1);

      await tester.pump(const Duration(milliseconds: 50));
      expect(dotScale(tester, 0), 1);
      expect(dotFill(tester, 0), primary);
    });

    testWidgets('a digit taken back empties its dot without shrinking it', (
      tester,
    ) async {
      await pumpPad(tester);
      await tapDigits(tester, '1');
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('pin-delete')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(dotScale(tester, 0), 1);
      expect(dotFill(tester, 0)!.a, inExclusiveRange(0, 1));
      await tester.pump(const Duration(milliseconds: 50));
      expect(dotFill(tester, 0)!.a, 0);
    });

    testWidgets('a PIN turned down shakes the filled dots once, then starts '
        'again', (tester) async {
      takesPin = false;
      await pumpPad(tester);
      final restingLeft = dotsLeft(tester);

      await tapDigits(tester, '1111');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 25));
      expect(dotsLeft(tester), greaterThan(restingLeft + 4));
      await tester.pump(const Duration(milliseconds: 50));
      expect(dotsLeft(tester), lessThan(restingLeft - 4));
      expect(progress(4), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 226));
      await tester.pump();
      expect(dotsLeft(tester), restingLeft);
      expect(progress(0), findsOneWidget);
      expect(completed, ['1111']);
    });

    testWidgets('a digit typed while the dots shake ends the shake and starts '
        'the next PIN', (tester) async {
      takesPin = false;
      await pumpPad(tester);
      final restingLeft = dotsLeft(tester);

      await tapDigits(tester, '1111');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 25));
      expect(dotsLeft(tester), isNot(restingLeft));

      await tapDigits(tester, '2');
      expect(progress(1), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 101));
      expect(dotsLeft(tester), restingLeft);

      await tester.pump(const Duration(milliseconds: 301));
      expect(progress(1), findsOneWidget);
      takesPin = true;
      await tapDigits(tester, '580');
      await tester.pump();
      expect(completed, ['1111', '2580']);
      expect(progress(0), findsOneWidget);
    });

    testWidgets('deleting while the dots shake empties them at once', (
      tester,
    ) async {
      takesPin = false;
      await pumpPad(tester);
      final restingLeft = dotsLeft(tester);

      await tapDigits(tester, '1111');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 25));
      await tester.tap(find.byKey(const ValueKey('pin-delete')));
      await tester.pump();

      expect(dotsLeft(tester), restingLeft);
      expect(progress(0), findsOneWidget);
    });

    testWidgets('reducing motion while the dots shake empties them at once', (
      tester,
    ) async {
      takesPin = false;
      await pumpPad(tester);
      final restingLeft = dotsLeft(tester);

      await tapDigits(tester, '1111');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 25));
      await pumpPad(tester, reducedMotion: true);

      expect(progress(0), findsOneWidget);
      expect(dotsLeft(tester), restingLeft);
    });

    testWidgets('a PIN taken does not shake the dots', (tester) async {
      await pumpPad(tester);
      final restingLeft = dotsLeft(tester);

      await tapDigits(tester, '1111');
      for (var step = 0; step < 6; step++) {
        await tester.pump(const Duration(milliseconds: 25));
        expect(dotsLeft(tester), restingLeft);
      }
    });

    testWidgets('under reduced motion dots neither grow nor shake', (
      tester,
    ) async {
      takesPin = false;
      await pumpPad(tester, reducedMotion: true);
      final restingLeft = dotsLeft(tester);

      await tapDigits(tester, '1');
      expect(dotScale(tester, 0), 1);
      expect(dotFill(tester, 0)!.a, 1);

      await tapDigits(tester, '111');
      await tester.pump();
      expect(progress(0), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 25));
      expect(dotsLeft(tester), restingLeft);
    });
  });
}
