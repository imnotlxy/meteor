import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/chat_room/create_poll_dialog.dart';

void main() {
  late PollDraft? result;

  Future<void> openDialog(WidgetTester tester) async {
    result = null;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await showCreatePollDialog(context),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<void> fillIn(WidgetTester tester) async {
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), ' Lunch? ');
    await tester.enterText(fields.at(1), 'Noodles');
    await tester.enterText(fields.at(2), 'Rice');
  }

  testWidgets('creating a poll closes the dialog cleanly and returns it', (
    tester,
  ) async {
    await openDialog(tester);
    await fillIn(tester);

    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(find.byType(CreatePollDialog), findsNothing);
    expect(result?.question, 'Lunch?');
    expect(result?.answers, ['Noodles', 'Rice']);
    expect(result?.hideResultsUntilClosed, isFalse);
  });

  testWidgets('cancelling closes the dialog cleanly and returns nothing', (
    tester,
  ) async {
    await openDialog(tester);
    await fillIn(tester);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.byType(CreatePollDialog), findsNothing);
    expect(result, isNull);
  });

  testWidgets('removing an answer keeps the others', (tester) async {
    await openDialog(tester);
    await tester.tap(find.text('Add option'));
    await tester.pumpAndSettle();
    await fillIn(tester);
    await tester.enterText(find.byType(TextField).at(3), 'Soup');

    await tester.tap(find.byTooltip('Remove option').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(result?.answers, ['Rice', 'Soup']);
  });
}
