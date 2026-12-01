import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/report_message_dialog.dart';

import '../support/app_harness.dart';

void main() {
  late String? result;

  Future<void> openAndType(WidgetTester tester) async {
    result = 'unset';
    await pumpApp(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () async =>
              result = await showReportMessageDialog(context),
          child: const Text('open'),
        ),
      ),
      locale: const Locale('en'),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), ' spam ');
  }

  testWidgets('reporting closes the dialog cleanly with the trimmed reason', (
    tester,
  ) async {
    await openAndType(tester);

    await tester.tap(find.widgetWithText(FilledButton, 'Report'));
    await tester.pumpAndSettle();

    expect(find.byType(ReportMessageDialog), findsNothing);
    expect(result, 'spam');
  });

  testWidgets('cancelling closes the dialog cleanly and returns nothing', (
    tester,
  ) async {
    await openAndType(tester);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.byType(ReportMessageDialog), findsNothing);
    expect(result, isNull);
  });
}
