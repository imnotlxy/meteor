import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';

void main() {
  group('Voice record button', () {
    late List<String> calls;
    late ValueNotifier<Offset> slide;

    Widget buildButton({bool isHolding = false, TextDirection? direction}) {
      final button = voiceRecordButtonForTesting(
        isHolding: isHolding,
        slide: slide,
        onStart: ({required bool locked}) async =>
            calls.add(locked ? 'start locked' : 'start held'),
        onFinish: ({bool discard = false}) async =>
            calls.add(discard ? 'discard' : 'finish'),
        onLock: () => calls.add('lock'),
      );
      return MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: Scaffold(
          body: Center(
            child: direction == null
                ? button
                : Directionality(textDirection: direction, child: button),
          ),
        ),
      );
    }

    Offset buttonCenter(WidgetTester tester) =>
        tester.getCenter(find.byIcon(Icons.mic_none_rounded));

    setUp(() {
      calls = [];
      slide = ValueNotifier(Offset.zero);
    });
    tearDown(() => slide.dispose());

    testWidgets('starts locked when activated with the keyboard', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton());

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(calls, ['start locked']);
    });

    testWidgets('exposes a tap action that starts locked', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(buildButton());

      tester.semantics.tap(find.semantics.byLabel('Voice message'));
      await tester.pump();

      expect(calls, ['start locked']);
      semantics.dispose();
    });

    testWidgets('locks a held recording when activated by the keyboard', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton(isHolding: true));

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      expect(calls, ['lock']);
    });

    testWidgets('records while pressed and held', (tester) async {
      await tester.pumpWidget(buildButton());

      final gesture = await tester.startGesture(buttonCenter(tester));
      await tester.pump(const Duration(seconds: 2));
      expect(calls, ['start held']);

      await gesture.up();
      await tester.pump();
      expect(calls, ['start held', 'finish']);
    });

    testWidgets('keeps the recording through small movements', (tester) async {
      await tester.pumpWidget(buildButton());

      final gesture = await tester.startGesture(buttonCenter(tester));
      await tester.pump();
      for (final step in const [
        Offset(-30, 0),
        Offset(0, -30),
        Offset(25, 20),
        Offset(-20, 10),
      ]) {
        await gesture.moveBy(step);
        await tester.pump();
      }
      expect(calls, ['start held']);

      await gesture.up();
      await tester.pump();
      expect(calls, ['start held', 'finish']);
    });

    testWidgets('cancels on release past the slide distance', (tester) async {
      await tester.pumpWidget(buildButton(isHolding: true));

      final gesture = await tester.startGesture(buttonCenter(tester));
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();
      expect(calls, ['start held']);
      expect(slide.value.dx, 80);

      await gesture.up();
      await tester.pump();
      expect(calls, ['start held', 'discard']);
    });

    testWidgets('sliding back takes the cancelling back', (tester) async {
      await tester.pumpWidget(buildButton(isHolding: true));

      final gesture = await tester.startGesture(buttonCenter(tester));
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(60, 0));
      await tester.pump();

      await gesture.up();
      await tester.pump();
      expect(calls, ['start held', 'finish']);
    });

    testWidgets('mirrors the cancelling slide right to left', (tester) async {
      await tester.pumpWidget(
        buildButton(isHolding: true, direction: TextDirection.rtl),
      );

      final gesture = await tester.startGesture(buttonCenter(tester));
      await gesture.moveBy(const Offset(80, 0));
      await tester.pump();
      await gesture.up();
      await tester.pump();

      expect(calls, ['start held', 'discard']);
    });

    testWidgets('locks once slid up, and letting go changes nothing', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton(isHolding: true));

      final gesture = await tester.startGesture(buttonCenter(tester));
      await gesture.moveBy(const Offset(0, -80));
      await tester.pump();
      expect(calls, ['start held', 'lock']);

      await gesture.moveBy(const Offset(-200, 0));
      await gesture.up();
      await tester.pump();
      expect(calls, ['start held', 'lock']);
    });

    testWidgets('does not lock while the slide is cancelling', (tester) async {
      await tester.pumpWidget(buildButton(isHolding: true));

      final gesture = await tester.startGesture(buttonCenter(tester));
      await gesture.moveBy(const Offset(-80, 0));
      await gesture.moveBy(const Offset(0, -80));
      await tester.pump();
      await gesture.up();
      await tester.pump();

      expect(calls, ['start held', 'discard']);
    });

    testWidgets('a press the system takes away keeps the recording', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton(isHolding: true));

      final gesture = await tester.startGesture(buttonCenter(tester));
      await gesture.cancel();
      await tester.pump();

      expect(calls, ['start held', 'lock']);
    });

    testWidgets('a second finger does not end the press', (tester) async {
      await tester.pumpWidget(buildButton(isHolding: true));

      final first = await tester.startGesture(buttonCenter(tester));
      final second = await tester.startGesture(
        buttonCenter(tester),
        pointer: 7,
      );
      await second.up();
      await tester.pump();
      expect(calls, ['start held']);

      await first.up();
      await tester.pump();
      expect(calls, ['start held', 'finish']);
    });

    testWidgets('a mouse click starts locked', (tester) async {
      await tester.pumpWidget(buildButton());

      final mouse = await tester.startGesture(
        buttonCenter(tester),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(calls, isEmpty);

      await mouse.up();
      await tester.pump();
      expect(calls, ['start locked']);
    });

    testWidgets('a mouse press let go off the button does nothing', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton());

      final mouse = await tester.startGesture(
        buttonCenter(tester),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveBy(const Offset(-100, 0));
      await mouse.up();
      await tester.pump();

      expect(calls, isEmpty);
    });

    testWidgets('a secondary mouse click does nothing', (tester) async {
      await tester.pumpWidget(buildButton());

      final mouse = await tester.startGesture(
        buttonCenter(tester),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryButton,
      );
      await mouse.up();
      await tester.pump();

      expect(calls, isEmpty);
    });

    Set<WidgetState> buttonStates(WidgetTester tester) => tester
        .widget<IconButton>(find.byType(IconButton))
        .statesController!
        .value;

    testWidgets('is a real button that a mouse hovers over and presses', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton());

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(buttonCenter(tester));
      await tester.pump();
      expect(buttonStates(tester), contains(WidgetState.hovered));

      await mouse.down(buttonCenter(tester));
      await tester.pump(const Duration(milliseconds: 200));
      expect(buttonStates(tester), contains(WidgetState.pressed));

      await mouse.up();
      await tester.pump();
      expect(buttonStates(tester), isNot(contains(WidgetState.pressed)));
      expect(calls, ['start locked']);
    });

    testWidgets('shows that a touch presses it, until it lets go', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton());

      final finger = await tester.startGesture(buttonCenter(tester));
      await tester.pump();
      expect(buttonStates(tester), contains(WidgetState.pressed));

      await finger.moveBy(const Offset(-30, 0));
      await tester.pump();
      expect(buttonStates(tester), contains(WidgetState.pressed));

      await finger.up();
      await tester.pump();
      expect(buttonStates(tester), isNot(contains(WidgetState.pressed)));
    });

    testWidgets('a short touch is no click on top of the press', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton());

      await tester.tapAt(buttonCenter(tester));
      await tester.pump(const Duration(milliseconds: 500));

      expect(calls, ['start held', 'finish']);
    });

    testWidgets('shows the keyboard focus like any other button', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton());

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      expect(buttonStates(tester), contains(WidgetState.focused));
    });

    testWidgets('has a touch target of 48', (tester) async {
      await tester.pumpWidget(buildButton());

      final button = tester.getSize(find.byType(IconButton));
      expect(button.width, greaterThanOrEqualTo(48));
      expect(button.height, greaterThanOrEqualTo(48));
    });

    testWidgets('holds a recording from every corner of its touch target', (
      tester,
    ) async {
      await tester.pumpWidget(buildButton());

      final inner = tester.getRect(find.byType(IconButton)).deflate(1);
      for (final corner in [
        inner.topLeft,
        inner.topRight,
        inner.bottomLeft,
        inner.bottomRight,
      ]) {
        calls.clear();

        final finger = await tester.startGesture(
          corner,
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await finger.up();
        await tester.pump(const Duration(milliseconds: 500));

        expect(calls, ['start held', 'finish'], reason: 'a press at $corner');
      }
    });

    testWidgets('shows what releasing will do', (tester) async {
      await tester.pumpWidget(buildButton(isHolding: true));
      expect(find.text('Slide up to lock'), findsOneWidget);
      expect(find.byIcon(Icons.delete_outline_rounded), findsNothing);

      final gesture = await tester.startGesture(buttonCenter(tester));
      await gesture.moveBy(const Offset(-80, 0));
      await tester.pump();
      expect(find.text('Release to cancel'), findsOneWidget);
      expect(find.text('Slide up to lock'), findsNothing);

      await gesture.up();
      await tester.pump();
    });
  });
}
