import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';

void main() {
  group('Selection highlight radius', () {
    const rounded = Radius.circular(16);

    test('a lone selected row is rounded all around', () {
      expect(
        selectionHighlightRadius(joinsPrevious: false, joinsNext: false),
        const BorderRadius.all(rounded),
      );
    });

    test('the first row of a run is rounded only at the top', () {
      expect(
        selectionHighlightRadius(joinsPrevious: false, joinsNext: true),
        const BorderRadius.vertical(top: rounded),
      );
    });

    test('the last row of a run is rounded only at the bottom', () {
      expect(
        selectionHighlightRadius(joinsPrevious: true, joinsNext: false),
        const BorderRadius.vertical(bottom: rounded),
      );
    });

    test('a row inside a run has square corners', () {
      expect(
        selectionHighlightRadius(joinsPrevious: true, joinsNext: true),
        BorderRadius.zero,
      );
    });
  });

  group('Merged selection highlights', () {
    late MessageSelectionController selection;

    setUp(() => selection = MessageSelectionController());
    tearDown(() => selection.dispose());

    final messages = [
      for (final id in ['a', 'b', 'c', 'd', 'e'])
        ChatMessage(
          id: id,
          eventId: '\$$id',
          senderId: '@bob:localhost',
          senderName: 'Bob',
          body: id,
          timestamp: DateTime(2026),
        ),
    ];

    /// Rows a..e where something (e.g. a day separator) sits between c and d.
    Future<void> pumpRows(WidgetTester tester, TextDirection direction) {
      String? linked(int index) =>
          index < 0 || index >= messages.length ? null : messages[index].id;
      return tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Directionality(
            textDirection: direction,
            child: Scaffold(
              body: Column(
                children: [
                  for (var i = 0; i < messages.length; i++)
                    selectableMessageRowForTesting(
                      message: messages[i],
                      selection: selection,
                      previousRowMessageId: i == 3 ? null : linked(i - 1),
                      nextRowMessageId: i == 2 ? null : linked(i + 1),
                      child: SizedBox(height: 40, child: Text(messages[i].id)),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    BorderRadiusGeometry? radiusOf(WidgetTester tester, String id) {
      final container = tester.widget<AnimatedContainer>(
        find
            .descendant(
              of: find.ancestor(
                of: find.text(id),
                matching: find.byType(Stack),
              ),
              matching: find.byType(AnimatedContainer),
            )
            .first,
      );
      return (container.decoration! as BoxDecoration).borderRadius;
    }

    for (final direction in TextDirection.values) {
      testWidgets('adjacent rows merge, separated ones do not ($direction)', (
        tester,
      ) async {
        await pumpRows(tester, direction);
        selection.start(messages[0]);
        for (final id in [1, 2, 3, 4]) {
          if (id != 1) selection.toggle(messages[id]);
        }
        // Selected: a, c, d, e. b is not selected, c|d are split.
        await tester.pumpAndSettle();

        const rounded = Radius.circular(16);
        expect(radiusOf(tester, 'a'), const BorderRadius.all(rounded));
        expect(radiusOf(tester, 'c'), const BorderRadius.all(rounded));
        expect(
          radiusOf(tester, 'd'),
          const BorderRadius.vertical(top: rounded),
        );
        expect(
          radiusOf(tester, 'e'),
          const BorderRadius.vertical(bottom: rounded),
        );

        selection.toggle(messages[1]);
        await tester.pumpAndSettle();

        expect(
          radiusOf(tester, 'a'),
          const BorderRadius.vertical(top: rounded),
        );
        expect(radiusOf(tester, 'b'), BorderRadius.zero);
        expect(
          radiusOf(tester, 'c'),
          const BorderRadius.vertical(bottom: rounded),
        );
      });
    }
  });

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
          localizationsDelegates: appLocalizationsDelegates,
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
