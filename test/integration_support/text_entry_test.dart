// The end-to-end scenarios type through `typeWithKeyboard`, whose wait for
// the keyboard is checked here with a window focus that leaves and comes back
// at frames the test chooses.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../integration_test/support/text_entry.dart';

void main() {
  testWidgets(
    'types once a window that lost the focus after the field took the '
    'keyboard has it back',
    (tester) async {
      FocusManager.instance.listenToApplicationLifecycleChangesIfSupported();
      addTearDown(
        () => tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        ),
      );
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Material(child: TextField(controller: controller)),
        ),
      );

      final focusNode = tester
          .state<EditableTextState>(find.byType(EditableText))
          .widget
          .focusNode;
      var framesWithoutFocus = 0;
      var hasLostFocus = false;
      focusNode.addListener(() {
        if (!focusNode.hasFocus || hasLostFocus) return;
        hasLostFocus = true;
        tester.binding.addPostFrameCallback((_) {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
        });
      });

      await typeWithKeyboard(
        tester,
        find.byType(TextField),
        'meteor.example',
        waitUntil: (description, condition) async {
          while (!condition()) {
            framesWithoutFocus++;
            if (framesWithoutFocus == 3) {
              tester.binding.handleAppLifecycleStateChanged(
                AppLifecycleState.resumed,
              );
            }
            if (framesWithoutFocus > 10) {
              fail('gave up waiting for $description');
            }
            await tester.pump();
          }
        },
      );

      expect(hasLostFocus, isTrue);
      expect(controller.text, 'meteor.example');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}
