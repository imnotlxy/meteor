import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';

void main() {
  group('Selectable message row', () {
    final message = ChatMessage(
      id: 'm1',
      eventId: r'$m1',
      senderId: '@bob:localhost',
      senderName: 'Bob',
      body: 'Saturday?',
      timestamp: DateTime(2026),
    );
    late MessageSelectionController selection;
    late int bubbleTaps;

    setUp(() {
      selection = MessageSelectionController();
      bubbleTaps = 0;
    });
    tearDown(() => selection.dispose());

    Future<void> pumpRow(WidgetTester tester) {
      return tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: selectableMessageRowForTesting(
              message: message,
              selection: selection,
              child: TextButton(
                onPressed: () => bubbleTaps++,
                child: const Text('bubble'),
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('passes taps through outside selection mode', (tester) async {
      await pumpRow(tester);

      await tester.tap(find.text('bubble'));
      expect(bubbleTaps, 1);
      expect(selection.isActive, isFalse);
    });

    testWidgets('toggles the message instead of the bubble while selecting', (
      tester,
    ) async {
      await pumpRow(tester);
      selection.start(_otherMessage);
      await tester.pumpAndSettle();

      await tester.tap(find.text('bubble'));
      await tester.pumpAndSettle();

      expect(bubbleTaps, 0);
      expect(selection.isSelected('m1'), isTrue);
      expect(find.byIcon(Icons.check), findsOneWidget);
    });
  });
}

final _otherMessage = ChatMessage(
  id: 'other',
  eventId: r'$other',
  senderId: '@alice:localhost',
  senderName: 'Alice',
  body: 'Hi',
  timestamp: DateTime(2026),
);
