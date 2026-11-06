import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/search_clear_button.dart';

void main() {
  testWidgets('shows up with text and clears it', (tester) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    var cleared = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SearchClearButton(
            controller: controller,
            tooltip: 'Clear',
            onCleared: () => cleared++,
          ),
        ),
      ),
    );
    expect(find.byTooltip('Clear'), findsNothing);

    controller.text = 'room';
    await tester.pump();
    await tester.tap(find.byTooltip('Clear'));
    await tester.pump();

    expect(controller.text, isEmpty);
    expect(cleared, 1);
    expect(find.byTooltip('Clear'), findsNothing);
  });
}
