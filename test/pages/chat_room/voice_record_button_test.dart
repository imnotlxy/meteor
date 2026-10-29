import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

void main() {
  group('Voice record button', () {
    late List<String> calls;

    Widget buildButton({required bool isRecordingVoice}) {
      return MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(
          body: Center(
            child: voiceRecordButtonForTesting(
              isRecordingVoice: isRecordingVoice,
              onStartVoiceRecording: () async => calls.add('start'),
              onFinishVoiceRecording: ({bool discard = false}) async =>
                  calls.add(discard ? 'discard' : 'finish'),
            ),
          ),
        ),
      );
    }

    setUp(() => calls = []);

    testWidgets('starts recording when activated with the keyboard', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton(isRecordingVoice: false));

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(calls, ['start']);
    });

    testWidgets('stops recording when activated with the keyboard', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton(isRecordingVoice: true));

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      expect(calls, ['finish']);
    });

    testWidgets('exposes a tap action that toggles recording', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(buildButton(isRecordingVoice: false));

      tester.semantics.tap(find.semantics.byLabel('Voice message'));
      await tester.pump();

      expect(calls, ['start']);
      semantics.dispose();
    });

    testWidgets('records while pressed and held', (tester) async {
      await tester.pumpWidget(buildButton(isRecordingVoice: false));

      final gesture = await tester.startGesture(
        tester.getCenter(find.byIcon(Icons.mic_none_rounded)),
      );
      await tester.pump(const Duration(seconds: 2));
      expect(calls, ['start']);

      await gesture.up();
      await tester.pump();
      expect(calls, ['start', 'finish']);
    });
  });
}
