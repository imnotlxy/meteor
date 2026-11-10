import 'package:flutter/widgets.dart' show EditableText, EditableTextState;
import 'package:flutter_test/flutter_test.dart';

/// Types [text] into the field [finder] matches while the keyboard is its.
///
/// A window that loses the focus takes the keyboard from its field until it
/// has the focus back, and text sent in between reaches no field and is gone
/// without an error. A window just shown is briefly without the focus, so
/// that happened to whatever a scenario typed first.
///
/// [waitUntil] pumps frames until its condition holds. Nothing may run
/// between its last check and the typing, so it has to return without
/// waiting for anything else once the condition holds.
Future<void> typeWithKeyboard(
  WidgetTester tester,
  Finder finder,
  String text, {
  required Future<void> Function(String description, bool Function() condition)
  waitUntil,
}) async {
  await tester.showKeyboard(finder);
  final field = tester.state<EditableTextState>(
    find.descendant(
      of: finder,
      matching: find.byType(EditableText),
      matchRoot: true,
    ),
  );
  await waitUntil(
    'the keyboard to be with ${finder.describeMatch(Plurality.one)}',
    () =>
        field.widget.focusNode.hasPrimaryFocus &&
        tester.testTextInput.hasAnyClients,
  );
  tester.testTextInput.enterText(text);
  await tester.pump();
}
