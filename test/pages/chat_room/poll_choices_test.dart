import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';

const _me = '@me:localhost';
const _carol = '@carol:localhost';

ChatPoll _poll({
  int maxSelections = 1,
  Set<String> selected = const {},
  Map<String, List<String>> voters = const {},
  bool hideResultsUntilClosed = false,
  bool isClosed = false,
}) {
  final resultsVisible = isClosed || !hideResultsUntilClosed;
  final voterCount = {for (final ids in voters.values) ...ids}.length;
  return ChatPoll(
    question: 'Lunch?',
    answers: [
      for (final id in ['noodles', 'rice', 'soup'])
        ChatPollAnswer(
          id: id,
          text: id,
          voteCount: resultsVisible ? voters[id]?.length ?? 0 : null,
          isSelected: selected.contains(id),
          voters: resultsVisible
              ? [
                  for (final userId in voters[id] ?? const <String>[])
                    ChatPollVoter(userId: userId, isMe: userId == _me),
                ]
              : const [],
        ),
    ],
    totalVotes: resultsVisible ? voterCount : null,
    hasVotes: voterCount > 0,
    maxSelections: maxSelections,
    hideResultsUntilClosed: hideResultsUntilClosed,
    resultsVisible: resultsVisible,
    isClosed: isClosed,
  );
}

ChatMessage _message(ChatPoll poll) => ChatMessage(
  id: 'poll',
  eventId: r'$poll',
  senderId: _carol,
  senderName: 'Carol',
  body: poll.question,
  timestamp: DateTime(2026, 11, 3),
  content: PollContent(poll),
);

void main() {
  late List<List<String>> votes;
  late List<String> shownVoters;

  setUp(() {
    votes = [];
    shownVoters = [];
  });

  Widget buildPoll(ChatPoll poll) => MaterialApp(
    localizationsDelegates: appLocalizationsDelegates,
    home: Scaffold(
      body: pollMessageContentForTesting(
        message: _message(poll),
        onVote: votes.add,
        onShowVoters: shownVoters.add,
      ),
    ),
  );

  group('choiceAfterTapping', () {
    test('a single choice poll takes the tapped answer instead', () {
      final poll = _poll(selected: {'rice'});
      expect(poll.choiceAfterTapping('soup'), ['soup']);
      expect(poll.choiceAfterTapping('rice'), ['rice']);
    });

    test('a multiple choice poll toggles answers up to its maximum', () {
      final poll = _poll(maxSelections: 2, selected: {'soup'});
      expect(poll.choiceAfterTapping('noodles'), ['noodles', 'soup']);
      expect(poll.choiceAfterTapping('soup'), isEmpty);

      final full = _poll(maxSelections: 2, selected: {'noodles', 'soup'});
      expect(full.choiceAfterTapping('rice'), isNull);
      expect(full.choiceAfterTapping('noodles'), ['soup']);
    });
  });

  testWidgets('a multiple choice poll shows checkboxes and its maximum', (
    tester,
  ) async {
    await tester.pumpWidget(buildPoll(_poll(maxSelections: 2)));

    expect(find.byIcon(Icons.check_box_outline_blank), findsNWidgets(3));
    expect(find.byIcon(Icons.radio_button_unchecked), findsNothing);
    expect(find.text('0 votes · Choose up to 2'), findsOneWidget);
  });

  testWidgets('a single choice poll keeps radio buttons', (tester) async {
    await tester.pumpWidget(buildPoll(_poll()));

    expect(find.byIcon(Icons.radio_button_unchecked), findsNWidgets(3));
    expect(find.text('0 votes'), findsOneWidget);
  });

  testWidgets('tapping toggles answers and sends the whole choice', (
    tester,
  ) async {
    await tester.pumpWidget(buildPoll(_poll(maxSelections: 2)));
    await tester.tap(find.text('rice'));
    await tester.pumpWidget(
      buildPoll(_poll(maxSelections: 2, selected: {'rice'})),
    );
    await tester.tap(find.text('noodles'));
    await tester.pumpWidget(
      buildPoll(_poll(maxSelections: 2, selected: {'rice', 'noodles'})),
    );
    await tester.tap(find.text('soup'));
    await tester.tap(find.text('rice'));
    await tester.pump();

    expect(votes, [
      ['rice'],
      ['noodles', 'rice'],
      ['noodles'],
    ]);
  });

  testWidgets('answers beyond the maximum are shown as unavailable', (
    tester,
  ) async {
    await tester.pumpWidget(
      buildPoll(_poll(maxSelections: 2, selected: {'rice', 'soup'})),
    );

    final noodles = tester.widget<Text>(find.text('noodles'));
    final rice = tester.widget<Text>(find.text('rice'));
    expect(noodles.style!.color!.a, lessThan(rice.style!.color!.a));
    await tester.tap(find.text('noodles'));
    expect(votes, isEmpty);
  });

  testWidgets('answers tell screen readers whether they are chosen', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      buildPoll(
        _poll(
          maxSelections: 2,
          selected: {'rice'},
          voters: {
            'rice': [_me],
          },
        ),
      ),
    );

    expect(
      tester.getSemantics(find.text('rice')),
      matchesSemantics(
        label: 'rice, 1 vote',
        isChecked: true,
        hasCheckedState: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
      ),
    );
    expect(
      tester.getSemantics(find.text('soup')),
      matchesSemantics(
        label: 'soup, 0 votes',
        hasCheckedState: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
      ),
    );
    semantics.dispose();
  });

  testWidgets('a disclosed poll with votes offers its voters', (tester) async {
    await tester.pumpWidget(
      buildPoll(
        _poll(
          voters: {
            'rice': [_carol],
          },
        ),
      ),
    );

    await tester.tap(find.text('Voters'));
    expect(shownVoters, ['rice']);
  });

  testWidgets('an undisclosed open poll shows no counts, only the own choice', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      buildPoll(
        _poll(
          hideResultsUntilClosed: true,
          selected: {'rice'},
          voters: {
            'rice': [_me, _carol],
          },
        ),
      ),
    );

    expect(find.text('Voters'), findsNothing);
    expect(find.text('Results hidden until poll ends'), findsOneWidget);
    expect(find.text('2'), findsNothing);
    expect(
      tester.getSemantics(find.text('rice')),
      matchesSemantics(
        label: 'rice',
        isChecked: true,
        hasCheckedState: true,
        isInMutuallyExclusiveGroup: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
      ),
    );
    semantics.dispose();
  });

  testWidgets('an undisclosed poll names its voters once ended', (
    tester,
  ) async {
    await tester.pumpWidget(
      buildPoll(
        _poll(
          hideResultsUntilClosed: true,
          isClosed: true,
          voters: {
            'rice': [_carol],
          },
        ),
      ),
    );

    expect(find.text('Voters'), findsOneWidget);
  });

  testWidgets('the voters sheet lists who chose each answer', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final poll = ValueNotifier<ChatPoll?>(
      _poll(
        maxSelections: 2,
        voters: {
          'rice': [_me, _carol],
          'soup': [_carol],
        },
      ),
    );
    addTearDown(poll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showPollVotersForTesting(
              context,
              poll: poll,
              initialAnswerId: 'rice',
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text(_carol), findsOneWidget);
    expect(find.text(_me), findsOneWidget);
    expect(find.text('You'), findsOneWidget);

    await tester.tap(find.text('noodles'));
    await tester.pumpAndSettle();
    expect(find.text('Nobody chose this option'), findsOneWidget);

    poll.value = null;
    await tester.pumpAndSettle();
    expect(find.text('Nobody chose this option'), findsNothing);
  });
}
