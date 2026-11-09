import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/widgets/min_tap_target.dart';

import '../../support/tap_target.dart';

void main() {
  late int presses;

  setUp(() => presses = 0);

  Widget wrap(Widget child) => MaterialApp(
    localizationsDelegates: appLocalizationsDelegates,
    home: Scaffold(
      body: Align(
        alignment: Alignment.bottomCenter,
        child: Padding(padding: const EdgeInsets.all(8), child: child),
      ),
    ),
  );

  final message = ChatMessage(
    id: 'a',
    eventId: r'$a',
    senderId: '@bob:localhost',
    senderName: 'Bob',
    body:
        'A message that is long enough to run into the cancel button, '
        'and then some more, and then some more again, so it surely does',
    timestamp: DateTime(2026),
  );

  testWidgets('cancelling a reply has a touch target, with the look it had', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        composeReplyPreviewForTesting(
          message: message,
          onCancel: () => presses++,
        ),
      ),
    );

    final close = find.byIcon(Icons.close_rounded);
    await expectMinTapTarget(tester, close, pressCount: () => presses);

    final preview = tester.getRect(find.byType(Stack).first);
    final button = tester.getRect(find.byType(IconButton));
    expect(button.size, const Size(34, 24));
    expect(preview.right - button.right, 6);
    expect(button.center.dy, preview.center.dy);
  });

  testWidgets('the text of a reply still ends beside the cancel button', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(composeReplyPreviewForTesting(message: message, onCancel: () {})),
    );

    final text = tester.getRect(find.textContaining('A message that is long'));
    final button = tester.getRect(find.byType(IconButton));
    expect(text.right, button.left);
  });

  testWidgets('the pending edit banner has a touch target', (tester) async {
    await tester.pumpWidget(
      wrap(pendingEditBannerForTesting(onPressed: () => presses++)),
    );

    await expectMinTapTarget(
      tester,
      find.byIcon(Icons.edit_note_rounded),
      pressCount: () => presses,
    );
  });

  group('A pending voice message', () {
    late int clears;

    setUp(() => clears = 0);

    Widget controls() => wrap(
      pendingVoiceControlsForTesting(
        color: Colors.black,
        onTogglePlayback: () => presses++,
        onClear: () => clears++,
      ),
    );

    testWidgets('can be cleared through a touch target', (tester) async {
      await tester.pumpWidget(controls());

      await expectMinTapTarget(
        tester,
        find.byIcon(Icons.close_rounded),
        pressCount: () => clears,
      );
      expect(presses, 0);
    });

    testWidgets('can be played through a touch target', (tester) async {
      await tester.pumpWidget(controls());

      await expectMinTapTarget(
        tester,
        find.byIcon(Icons.play_arrow_rounded),
        pressCount: () => presses,
      );
      expect(clears, 0);
    });

    testWidgets('keeps the height and the play button of before', (
      tester,
    ) async {
      await tester.pumpWidget(controls());

      final all = tester.getRect(find.byType(MinTapTarget).first);
      final bar = tester.getRect(find.byType(Row).first);
      final play = tester.getRect(find.byType(InkWell).first);
      expect(bar.height, 48);
      expect(play.size, const Size(38, 38));
      expect(play.left - all.left, 5);
      expect(play.center.dy, bar.center.dy);
    });
  });
}
