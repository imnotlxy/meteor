import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';

ChatMessage _pollMessage({String? selectedAnswerId, bool isClosed = false}) {
  return ChatMessage(
    id: 'poll',
    eventId: r'$poll',
    senderId: '@alice:localhost',
    senderName: 'Alice',
    body: 'Lunch?',
    timestamp: DateTime(2026, 10, 30),
    content: PollContent(
      ChatPoll(
        question: 'Lunch?',
        answers: [
          for (final id in ['noodles', 'rice'])
            ChatPollAnswer(
              id: id,
              text: id,
              voteCount: id == selectedAnswerId ? 1 : 0,
              isSelected: id == selectedAnswerId,
            ),
        ],
        totalVotes: selectedAnswerId == null ? 0 : 1,
        isClosed: isClosed,
      ),
    ),
  );
}

void main() {
  late List<List<String>> votes;
  late List<Object?> hapticTypes;

  setUp(() {
    votes = [];
    hapticTypes = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            hapticTypes.add(call.arguments);
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Widget buildPoll(ChatMessage message, {bool canVote = true}) {
    return MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: pollMessageContentForTesting(
          message: message,
          onVote: canVote ? votes.add : null,
        ),
      ),
    );
  }

  testWidgets('selecting and deselecting an answer clicks once per tap', (
    tester,
  ) async {
    await tester.pumpWidget(buildPoll(_pollMessage()));
    await tester.tap(find.text('rice'));
    await tester.pumpWidget(buildPoll(_pollMessage(selectedAnswerId: 'rice')));
    await tester.tap(find.text('rice'));
    await tester.pump();

    expect(votes, [
      ['rice'],
      ['rice'],
    ]);
    expect(hapticTypes, [
      'HapticFeedbackType.selectionClick',
      'HapticFeedbackType.selectionClick',
    ]);
  });

  testWidgets('synced vote results do not click', (tester) async {
    await tester.pumpWidget(buildPoll(_pollMessage()));
    await tester.pumpWidget(
      buildPoll(_pollMessage(selectedAnswerId: 'noodles')),
    );
    await tester.pump();

    expect(hapticTypes, isEmpty);
  });

  testWidgets('an ended poll neither votes nor clicks', (tester) async {
    await tester.pumpWidget(buildPoll(_pollMessage(isClosed: true)));
    await tester.tap(find.text('rice'));
    await tester.pump();

    expect(votes, isEmpty);
    expect(hapticTypes, isEmpty);
  });

  testWidgets('a poll that cannot take votes does not click', (tester) async {
    await tester.pumpWidget(buildPoll(_pollMessage(), canVote: false));
    await tester.tap(find.text('rice'));
    await tester.pump();

    expect(votes, isEmpty);
    expect(hapticTypes, isEmpty);
  });
}
