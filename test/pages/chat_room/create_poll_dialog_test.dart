import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/create_poll_dialog.dart';
import 'package:meteor/services/native/hub.dart';

/// Undisclosed and open, so the hub sends no counts, only whether anyone
/// voted.
ChatPoll _ownPoll({bool hasVotes = false, bool isClosed = false}) => ChatPoll(
  question: 'Lunch?',
  answers: const [
    ChatPollAnswer(id: 'a', text: 'Noodles'),
    ChatPollAnswer(id: 'b', text: 'Rice'),
    ChatPollAnswer(id: 'c', text: 'Soup'),
  ],
  hasVotes: hasVotes,
  maxSelections: 2,
  hideResultsUntilClosed: true,
  resultsVisible: false,
  isClosed: isClosed,
);

void main() {
  late PollDraft? result;
  HubException? sendFailure;

  Future<void> openDialog(WidgetTester tester) async {
    result = null;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await showCreatePollDialog(
              context,
              onSend: (_) async {
                if (sendFailure case final failure?) {
                  throw failure;
                }
              },
            ),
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
    expect(result?.maxSelections, 1);
  });

  testWidgets('voters can be allowed to choose several answers', (
    tester,
  ) async {
    await openDialog(tester);
    await fillIn(tester);

    await tester.tap(find.byType(DropdownButton<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(result?.maxSelections, 2);
  });

  testWidgets('removing answers lowers the maximum choices with them', (
    tester,
  ) async {
    await openDialog(tester);
    await tester.tap(find.text('Add option'));
    await tester.pumpAndSettle();
    await fillIn(tester);
    await tester.enterText(find.byType(TextField).at(3), 'Soup');
    await tester.tap(find.byType(DropdownButton<int>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('3').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Remove option').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(result?.maxSelections, 2);
  });

  group('editing', () {
    late ValueNotifier<ChatPoll?> livePoll;
    late List<PollDraft> saved;
    late PollEditOutcome outcome;
    late HubException? failure;

    setUp(() {
      livePoll = ValueNotifier(_ownPoll());
      saved = [];
      outcome = PollEditOutcome.sent;
      failure = null;
    });

    tearDown(() => livePoll.dispose());

    Future<void> openEditor(WidgetTester tester) async {
      result = null;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showEditPollDialog(
                context,
                poll: livePoll,
                onSave: (draft) async {
                  saved.add(draft);
                  if (failure case final failure?) {
                    throw failure;
                  }
                  return outcome;
                },
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('starts from the poll and saves the edit', (tester) async {
      await openEditor(tester);

      expect(find.text('Edit poll'), findsOneWidget);
      expect(find.text('Lunch?'), findsOneWidget);
      expect(find.text('Soup'), findsOneWidget);
      await tester.enterText(find.byType(TextField).at(0), 'Dinner?');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.byType(CreatePollDialog), findsNothing);
      expect(saved.single.question, 'Dinner?');
      expect(saved.single.answers, ['Noodles', 'Rice', 'Soup']);
      expect(saved.single.maxSelections, 2);
      expect(saved.single.hideResultsUntilClosed, isTrue);
      expect(result?.question, 'Dinner?');
    });

    testWidgets('a vote arriving while open blocks saving and says so', (
      tester,
    ) async {
      await openEditor(tester);

      livePoll.value = _ownPoll(hasVotes: true);
      await tester.pump();

      expect(
        find.text('Someone has voted, so this poll can no longer be edited.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(saved, isEmpty);
      expect(find.byType(CreatePollDialog), findsOneWidget);
    });

    testWidgets('stays open when the hub finds a vote the page had not seen', (
      tester,
    ) async {
      outcome = PollEditOutcome.hasVotes;
      await openEditor(tester);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(saved, hasLength(1));
      expect(find.byType(CreatePollDialog), findsOneWidget);
      expect(
        find.text('Someone has voted, so this poll can no longer be edited.'),
        findsOneWidget,
      );
    });

    testWidgets('a failed save keeps the editor and the draft and says so', (
      tester,
    ) async {
      failure = const HubException(
        'connection reset',
        code: HubErrorCode.network,
      );
      await openEditor(tester);
      await tester.enterText(find.byType(TextField).at(0), 'Dinner?');

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(saved, hasLength(1));
      expect(find.byType(CreatePollDialog), findsOneWidget);
      expect(find.text('Dinner?'), findsOneWidget);
      expect(find.textContaining('Failed to edit poll'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      failure = null;
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(saved, hasLength(2));
      expect(find.byType(CreatePollDialog), findsNothing);
      expect(result?.question, 'Dinner?');
    });

    testWidgets('an ended poll cannot be saved', (tester) async {
      await openEditor(tester);

      livePoll.value = _ownPoll(isClosed: true);
      await tester.pump();

      expect(
        find.text('This poll has ended and can no longer be edited.'),
        findsOneWidget,
      );
    });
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

  testWidgets('a poll that could not be sent keeps the dialog and what was '
      'filled in, and says so', (tester) async {
    sendFailure = const HubException(
      'connection reset',
      code: HubErrorCode.network,
    );
    addTearDown(() => sendFailure = null);
    await openDialog(tester);
    await fillIn(tester);

    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(find.byType(CreatePollDialog), findsOneWidget);
    expect(find.text('Noodles'), findsOneWidget);
    expect(find.textContaining('Failed to create poll'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);

    sendFailure = null;
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(find.byType(CreatePollDialog), findsNothing);
    expect(result?.question, 'Lunch?');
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
