import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/widgets/min_tap_target.dart';

import '../../support/tap_target.dart';

void main() {
  late int unsentTaps;

  setUp(() => unsentTaps = 0);

  Widget buildSlot(ChatMessageSendState state) {
    return MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: Center(
          child: sendStatusSlotForTesting(
            state: state,
            onTapUnsent: () => unsentTaps++,
          ),
        ),
      ),
    );
  }

  testWidgets('a waiting message shows a quiet clock that opens its actions', (
    tester,
  ) async {
    await tester.pumpWidget(buildSlot(ChatMessageSendState.waiting));

    final clock = tester.widget<Icon>(find.byIcon(Icons.schedule_rounded));
    final colorScheme = Theme.of(tester.element(find.byType(Scaffold)))
        .colorScheme;
    expect(clock.color, colorScheme.onSurfaceVariant);
    expect(find.byIcon(Icons.error_rounded), findsNothing);
    expect(find.bySemanticsLabel('Waiting to send. Show options.'), findsOne);

    await tester.tap(find.byIcon(Icons.schedule_rounded));
    expect(unsentTaps, 1);
  });

  testWidgets('a sending message shows a spinner without actions', (
    tester,
  ) async {
    await tester.pumpWidget(buildSlot(ChatMessageSendState.sending));

    expect(find.byType(CircularProgressIndicator), findsOne);
    expect(find.byIcon(Icons.schedule_rounded), findsNothing);
    await tester.tap(find.byType(CircularProgressIndicator));
    expect(unsentTaps, 0);
  });

  for (final (state, icon) in [
    (ChatMessageSendState.waiting, Icons.schedule_rounded),
    (ChatMessageSendState.failed, Icons.error_rounded),
  ]) {
    testWidgets('a ${state.name} message has a touch target', (tester) async {
      await tester.pumpWidget(buildSlot(state));
      await tester.pumpAndSettle();

      await expectMinTapTarget(
        tester,
        find.byIcon(icon),
        pressCount: () => unsentTaps,
      );
    });
  }

  testWidgets('a sending message takes no more room than its spinner', (
    tester,
  ) async {
    await tester.pumpWidget(buildSlot(ChatMessageSendState.sending));

    expect(tester.getSize(find.byType(MinTapTarget)).width, 26);
  });

  testWidgets('the indicator stays beside the bubble when it can be pressed', (
    tester,
  ) async {
    await tester.pumpWidget(buildSlot(ChatMessageSendState.failed));
    await tester.pumpAndSettle();

    final slot = tester.getRect(find.byType(MinTapTarget));
    final icon = tester.getRect(find.byIcon(Icons.error_rounded));
    expect(slot.right - icon.right, 6);
    expect(icon.size, const Size(20, 20));
  });
}
