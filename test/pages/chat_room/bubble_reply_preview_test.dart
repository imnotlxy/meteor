import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';

void main() {
  late int jumps;

  setUp(() => jumps = 0);

  Future<void> pumpPreview(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 240,
            child: bubbleReplyPreviewForTesting(
              message: ChatMessage(
                id: 'a',
                eventId: r'$a',
                senderId: '@bob:localhost',
                senderName: 'Bob',
                body: 'the original',
                timestamp: DateTime(2026),
              ),
              onTap: () => jumps++,
            ),
          ),
        ),
      ),
    ),
  );

  /// The highlight is painted on the material of the preview.
  Object inkOfPreview(WidgetTester tester) =>
      Material.of(tester.element(find.byType(InkWell)));

  Color hoverLayer(WidgetTester tester) =>
      Theme.of(tester.element(find.byType(InkWell))).colorScheme.primary
          .withValues(alpha: 0.08);

  testWidgets('a tap jumps to the original', (tester) async {
    await pumpPreview(tester);

    await tester.tap(find.text('the original'));

    expect(jumps, 1);
  });

  testWidgets('hovering it shows a state layer and a clickable cursor', (
    tester,
  ) async {
    await pumpPreview(tester);
    expect(
      inkOfPreview(tester),
      isNot(paints..rrect(color: hoverLayer(tester))),
    );

    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.text('the original')));
    await tester.pumpAndSettle();

    expect(inkOfPreview(tester), paints..rrect(color: hoverLayer(tester)));
    expect(
      RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.click,
    );
  });

  testWidgets('it can be reached and pressed with the keyboard', (
    tester,
  ) async {
    await pumpPreview(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(jumps, 1);
  });
}
