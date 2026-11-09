import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';

void main() {
  late MessageSelectionController selection;
  late int innerPresses;

  setUp(() {
    selection = MessageSelectionController();
    innerPresses = 0;
  });
  tearDown(() => selection.dispose());

  final messages = [
    for (final id in ['a', 'b'])
      ChatMessage(
        id: id,
        eventId: '\$$id',
        senderId: '@bob:localhost',
        senderName: 'Bob',
        body: id,
        timestamp: DateTime(2026),
      ),
  ];

  Future<void> pumpRows(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: Column(
          children: [
            for (final message in messages)
              selectableMessageRowForTesting(
                message: message,
                selection: selection,
                child: TextButton(
                  onPressed: () => innerPresses++,
                  child: Text(message.id),
                ),
              ),
          ],
        ),
      ),
    ),
  );

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();
  }

  testWidgets('Space toggles the focused row', (tester) async {
    await pumpRows(tester);
    selection.start(messages.last);
    await tester.pumpAndSettle();

    await press(tester, LogicalKeyboardKey.tab);
    await press(tester, LogicalKeyboardKey.space);
    expect(selection.isSelected('a'), isTrue);

    await press(tester, LogicalKeyboardKey.space);
    expect(selection.isSelected('a'), isFalse);
    expect(selection.isSelected('b'), isTrue);
    expect(innerPresses, 0);
  });

  testWidgets('Enter toggles the focused row, and Tab moves on', (
    tester,
  ) async {
    await pumpRows(tester);
    selection.start(messages.first);
    await tester.pumpAndSettle();

    await press(tester, LogicalKeyboardKey.tab);
    await press(tester, LogicalKeyboardKey.tab);
    await press(tester, LogicalKeyboardKey.enter);

    expect(selection.isSelected('b'), isTrue);
    expect(selection.isSelected('a'), isTrue);
    expect(innerPresses, 0);
  });

  testWidgets('marks the focused row', (tester) async {
    await pumpRows(tester);
    selection.start(messages.last);
    await tester.pumpAndSettle();

    bool isMarked() => tester
        .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
        .map((container) => container.decoration)
        .whereType<BoxDecoration>()
        .any(
          (decoration) =>
              decoration.border != null &&
              decoration.shape == BoxShape.rectangle,
        );

    expect(isMarked(), isFalse);
    await press(tester, LogicalKeyboardKey.tab);
    expect(isMarked(), isTrue);
  });

  testWidgets('a row that cannot be selected takes no focus', (tester) async {
    final unsent = ChatMessage(
      id: 'unsent',
      senderId: '@bob:localhost',
      senderName: 'Bob',
      body: 'unsent',
      timestamp: DateTime(2026),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(
          body: Column(
            children: [
              selectableMessageRowForTesting(
                message: unsent,
                selection: selection,
                child: const Text('unsent'),
              ),
              selectableMessageRowForTesting(
                message: messages.first,
                selection: selection,
                child: const Text('a'),
              ),
              selectableMessageRowForTesting(
                message: messages.last,
                selection: selection,
                child: const Text('b'),
              ),
            ],
          ),
        ),
      ),
    );
    selection.start(messages.last);
    await tester.pumpAndSettle();

    await press(tester, LogicalKeyboardKey.tab);
    await press(tester, LogicalKeyboardKey.space);

    expect(selection.isSelected('a'), isTrue);
  });

  testWidgets('outside selection mode, focus goes to what is in the row', (
    tester,
  ) async {
    await pumpRows(tester);

    await press(tester, LogicalKeyboardKey.tab);
    await press(tester, LogicalKeyboardKey.space);

    expect(selection.isActive, isFalse);
    expect(innerPresses, 1);
  });
}
