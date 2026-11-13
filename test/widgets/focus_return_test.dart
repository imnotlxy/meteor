import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/widgets/focus_return.dart';

void main() {
  late StateSetter setBusy;
  var busy = false;

  Future<void> pumpFields(WidgetTester tester) async {
    busy = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              StatefulBuilder(
                builder: (context, setState) {
                  setBusy = (update) => setState(update);
                  return FocusReturn(
                    busy: busy,
                    child: Column(
                      children: [
                        TextField(key: const Key('first'), enabled: !busy),
                        TextField(key: const Key('second'), enabled: !busy),
                      ],
                    ),
                  );
                },
              ),
              const TextField(key: Key('outside')),
            ],
          ),
        ),
      ),
    );
  }

  FocusNode? focusOf(WidgetTester tester, String key) => tester
      .widget<EditableText>(
        find.descendant(
          of: find.byKey(Key(key)),
          matching: find.byType(EditableText),
        ),
      )
      .focusNode;

  bool hasFocus(WidgetTester tester, String key) =>
      focusOf(tester, key)!.hasPrimaryFocus;

  testWidgets('gives focus back to the field that had it once busy ends', (
    tester,
  ) async {
    await pumpFields(tester);
    await tester.tap(find.byKey(const Key('second')));
    await tester.pump();

    setBusy(() => busy = true);
    await tester.pump();
    expect(hasFocus(tester, 'second'), isFalse);

    setBusy(() => busy = false);
    await tester.pump();
    await tester.pump();
    expect(hasFocus(tester, 'second'), isTrue);
  });

  testWidgets('leaves focus alone when none of its fields had it', (
    tester,
  ) async {
    await pumpFields(tester);

    setBusy(() => busy = true);
    await tester.pump();
    setBusy(() => busy = false);
    await tester.pump();
    await tester.pump();

    expect(hasFocus(tester, 'first'), isFalse);
    expect(hasFocus(tester, 'second'), isFalse);
  });

  testWidgets('keeps focus where the user moved it while busy', (tester) async {
    await pumpFields(tester);
    await tester.tap(find.byKey(const Key('first')));
    await tester.pump();

    setBusy(() => busy = true);
    await tester.pump();
    await tester.tap(find.byKey(const Key('outside')));
    await tester.pump();
    setBusy(() => busy = false);
    await tester.pump();
    await tester.pump();

    expect(hasFocus(tester, 'outside'), isTrue);
    expect(hasFocus(tester, 'first'), isFalse);
  });
}
