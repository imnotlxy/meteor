import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';

import '../../support/silent_native.dart';

const _systemIndex = 34;
const _unsentIndex = 33;

/// Messages m0 (oldest) to m39, of which m34 is a system event and m33 an
/// unsent local echo.
final _messages = [
  for (var i = 0; i < 40; i++)
    ChatMessage(
      id: 'm$i',
      eventId: i == _unsentIndex ? null : '\$m$i',
      senderId: '@bob:localhost',
      senderName: 'Bob',
      body: 'Message $i',
      content: i == _systemIndex
          ? const RoomEventContent(
              RoomEvent(kind: RoomEventKind.memberJoined, senderName: 'Bob'),
            )
          : TextContent.text,
      timestamp: DateTime(2026, 1, 1, 10, i),
    ),
];

const _stripX = 30.0;
const _bubbleX = 400.0;

void main() {
  useSilentNative();

  late MessageSelectionController selection;
  late ScrollController scrollController;

  setUp(() {
    selection = MessageSelectionController();
    scrollController = ScrollController();
  });
  tearDown(() {
    selection.dispose();
    scrollController.dispose();
  });

  Future<void> pumpList(
    WidgetTester tester, {
    TextDirection direction = TextDirection.ltr,
    List<ChatMessage>? messages,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Directionality(
          textDirection: direction,
          child: Scaffold(
            body: messageListForTesting(
              messages: messages ?? _messages,
              scrollController: scrollController,
              selection: selection,
              onOpenThread: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// The list of the other tests as `room`, with a second one as `thread`
  /// that has a selection of its own.
  Future<MessageSelectionController> pumpWithThread(
    WidgetTester tester, {
    required Widget Function(Widget room, Widget thread) layout,
  }) async {
    final threadSelection = MessageSelectionController();
    final threadScrollController = ScrollController();
    addTearDown(threadSelection.dispose);
    addTearDown(threadScrollController.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Scaffold(
          body: layout(
            KeyedSubtree(
              key: const ValueKey('room'),
              child: messageListForTesting(
                messages: _messages,
                scrollController: scrollController,
                selection: selection,
                onOpenThread: (_) {},
              ),
            ),
            KeyedSubtree(
              key: const ValueKey('thread'),
              child: messageListForTesting(
                messages: _messages,
                scrollController: threadScrollController,
                selection: threadSelection,
                onOpenThread: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return threadSelection;
  }

  Future<void> pressShiftAnd(
    WidgetTester tester,
    LogicalKeyboardKey key,
  ) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
  }

  Future<void> startSelecting(WidgetTester tester, int index) async {
    selection.start(_messages[index]);
    await tester.pumpAndSettle();
  }

  double rowY(WidgetTester tester, int index) =>
      tester.getCenter(find.byKey(ValueKey('selectable-m$index'))).dy;

  Set<int> selected() => {
    for (var i = 0; i < _messages.length; i++)
      if (selection.isSelected('m$i')) i,
  };

  /// Moves in steps, as a finger does, so that the drag is told from a tap
  /// before it reaches the row it is going to.
  Future<void> dragTo(
    WidgetTester tester,
    TestGesture gesture,
    Offset from,
    Offset to,
  ) async {
    const steps = 4;
    for (var step = 1; step <= steps; step++) {
      await gesture.moveTo(Offset.lerp(from, to, step / steps)!);
      await tester.pump();
    }
  }

  testWidgets('a drag along the check marks selects the rows it passes, and '
      'going back gives them back', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final from = Offset(_stripX, rowY(tester, 38));
    final far = Offset(_stripX, rowY(tester, 35));
    final near = Offset(_stripX, rowY(tester, 37));

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, far);
    expect(selected(), {35, 36, 37, 38, 39});

    await dragTo(tester, gesture, far, near);
    expect(selected(), {37, 38, 39});

    await gesture.up();
    await tester.pumpAndSettle();
    expect(selected(), {37, 38, 39});
    expect(scrollController.offset, 0);
  });

  testWidgets('a quick drag begins at the row the finger came down on', (
    tester,
  ) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final to = Offset(_stripX, rowY(tester, 35));

    final gesture = await tester.startGesture(
      Offset(_stripX, rowY(tester, 38)),
    );
    await gesture.moveTo(to);
    await tester.pump();
    await gesture.moveTo(to + const Offset(0, 1));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(selected(), {35, 36, 37, 38, 39});
  });

  testWidgets('a drag that begins on a selected row deselects, and leaves '
      'the mode only once it ends with nothing selected', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    selection.toggle(_messages[38]);
    selection.toggle(_messages[36]);
    await tester.pumpAndSettle();
    final from = Offset(_stripX, rowY(tester, 39));
    final far = Offset(_stripX, rowY(tester, 36));
    final near = Offset(_stripX, rowY(tester, 38));

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, far);
    expect(selected(), isEmpty);
    expect(selection.isActive, isTrue);

    await dragTo(tester, gesture, far, near);
    expect(selected(), {36});

    await dragTo(tester, gesture, near, far);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(selection.isActive, isFalse);
  });

  testWidgets('a range passes over a system event and an unsent message', (
    tester,
  ) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final from = Offset(_stripX, rowY(tester, 36));
    final to = Offset(_stripX, rowY(tester, 31));

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, to);
    await gesture.up();
    await tester.pumpAndSettle();

    expect(selected(), {31, 32, 35, 36, 39});
  });

  testWidgets('a finger on the bubbles scrolls the list and selects nothing', (
    tester,
  ) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final from = Offset(_bubbleX, rowY(tester, 36));

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, from + const Offset(0, 120));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(scrollController.offset, greaterThan(50));
    expect(selected(), {39});
  });

  testWidgets('outside the selection mode a drag along the leading edge '
      'scrolls the list', (tester) async {
    await pumpList(tester);
    final from = Offset(_stripX, rowY(tester, 36));

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, from + const Offset(0, 120));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(scrollController.offset, greaterThan(50));
    expect(selection.isActive, isFalse);
  });

  testWidgets('with the text running right to left the check marks are '
      'dragged along the right edge', (tester) async {
    await pumpList(tester, direction: TextDirection.rtl);
    await startSelecting(tester, 39);
    final width = tester.getSize(find.byType(MessageList)).width;
    final from = Offset(width - _stripX, rowY(tester, 38));
    final to = Offset(width - _stripX, rowY(tester, 36));

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, to);
    await gesture.up();
    await tester.pumpAndSettle();

    expect(selected(), {36, 37, 38, 39});
  });

  testWidgets('held at the top edge, a drag scrolls the list along and '
      'selects what comes into view', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final from = Offset(_stripX, rowY(tester, 38));
    final top = tester.getTopLeft(find.byType(MessageList)).dy;

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, Offset(_stripX, top + 40));
    final offsetNearEdge = await _scrolledIn(
      tester,
      scrollController,
      const Duration(milliseconds: 500),
    );
    expect(offsetNearEdge, greaterThan(0));

    await gesture.moveTo(Offset(_stripX, top + 2));
    await tester.pump();
    final offsetAtEdge = await _scrolledIn(
      tester,
      scrollController,
      const Duration(milliseconds: 500),
    );
    expect(offsetAtEdge, greaterThan(offsetNearEdge * 1.5));

    // By now the pointer is above the oldest row, over the note that the
    // conversation begins there.
    await tester.pump(const Duration(seconds: 2));
    expect(scrollController.offset, scrollController.position.maxScrollExtent);
    expect(selected(), {
      for (var i = 0; i <= 39; i++)
        if (i != _systemIndex && i != _unsentIndex) i,
    }, reason: 'rows that scrolled past under the pointer are all selected');

    scrollController.jumpTo(600);
    await tester.pump();
    await gesture.moveTo(Offset(_stripX, top + 300));
    await tester.pump();
    final offsetAwayFromEdge = scrollController.offset;
    await tester.pump(const Duration(milliseconds: 500));
    expect(scrollController.offset, offsetAwayFromEdge);

    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('the list stops scrolling along when the drag ends', (
    tester,
  ) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final from = Offset(_stripX, rowY(tester, 38));
    final top = tester.getTopLeft(find.byType(MessageList)).dy;

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, Offset(_stripX, top + 2));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pump();
    final offset = scrollController.offset;
    await tester.pump(const Duration(milliseconds: 500));

    expect(offset, greaterThan(0));
    expect(scrollController.offset, offset);
  });

  testWidgets('the list stops scrolling along when the selection is given '
      'up during the drag', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final from = Offset(_stripX, rowY(tester, 38));
    final top = tester.getTopLeft(find.byType(MessageList)).dy;

    final gesture = await tester.startGesture(from);
    await dragTo(tester, gesture, from, Offset(_stripX, top + 2));
    await tester.pump(const Duration(milliseconds: 300));
    selection.clear();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    final offset = scrollController.offset;
    await tester.pump(const Duration(milliseconds: 500));
    expect(scrollController.offset, offset);

    await gesture.moveTo(Offset(_stripX, top + 200));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(selection.isActive, isFalse);
  });

  testWidgets('Shift and a click select from the row picked before to this '
      'one, and again from the same row', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    await tester.tapAt(Offset(_bubbleX, rowY(tester, 37)));
    await tester.pump();
    expect(selected(), {37, 39});

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tapAt(Offset(_bubbleX, rowY(tester, 32)));
    await tester.pump();
    expect(selected(), {32, 35, 36, 37, 39});

    await tester.tapAt(Offset(_bubbleX, rowY(tester, 36)));
    await tester.pump();
    expect(selected(), {36, 37, 39});

    await tester.tapAt(Offset(_bubbleX, rowY(tester, 38)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(selected(), {37, 38, 39});
  });

  testWidgets('Shift with the arrows moves the end of the range by a '
      'message, past those that cannot be selected', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 36);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(selected(), {32, 35, 36});

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(selected(), {35, 36});

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(selected(), {36, 37});
  });

  testWidgets('Shift with the arrows goes on from the message before the '
      'end of the range when that end is deleted', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 36);
    await pressShiftAnd(tester, LogicalKeyboardKey.arrowDown);
    await pressShiftAnd(tester, LogicalKeyboardKey.arrowDown);
    expect(selected(), {36, 37, 38});

    final withoutEnd = [..._messages]..removeAt(38);
    selection.syncWith(withoutEnd);
    await pumpList(tester, messages: withoutEnd);
    expect(selected(), {36, 37});

    await pressShiftAnd(tester, LogicalKeyboardKey.arrowDown);
    expect(selected(), {36, 37, 39});
    await pressShiftAnd(tester, LogicalKeyboardKey.arrowUp);
    await pressShiftAnd(tester, LogicalKeyboardKey.arrowUp);
    expect(selected(), {36});
  });

  testWidgets('of a room and its thread side by side, Shift with the arrows '
      'means the one that began selecting last or was last pressed on', (
    tester,
  ) async {
    final threadSelection = await pumpWithThread(
      tester,
      layout: (room, thread) => Row(
        children: [
          Expanded(child: room),
          Expanded(child: thread),
        ],
      ),
    );
    Set<String> inThread() => {
      for (final message in threadSelection.selectedMessages) message.id,
    };
    await startSelecting(tester, 36);
    threadSelection.start(_messages[36]);
    await tester.pumpAndSettle();

    await pressShiftAnd(tester, LogicalKeyboardKey.arrowUp);
    expect(inThread(), {'m35', 'm36'});
    expect(selected(), {36});

    await tester.tapAt(
      tester.getCenter(
        find.descendant(
          of: find.byKey(const ValueKey('room')),
          matching: find.byKey(const ValueKey('selectable-m38')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(selected(), {36, 38});

    await pressShiftAnd(tester, LogicalKeyboardKey.arrowUp);
    expect(selected(), {36, 37, 38});
    expect(inThread(), {'m35', 'm36'});
  });

  testWidgets('of a room and its thread side by side, Shift with the arrows '
      'means the one the focus moved into', (tester) async {
    final threadSelection = await pumpWithThread(
      tester,
      layout: (room, thread) => Row(
        children: [
          Expanded(child: room),
          Expanded(child: thread),
        ],
      ),
    );
    await startSelecting(tester, 36);
    threadSelection.start(_messages[36]);
    await tester.pumpAndSettle();

    Focus.of(
      tester.element(
        find
            .descendant(
              of: find.descendant(
                of: find.byKey(const ValueKey('room')),
                matching: find.byKey(const ValueKey('selectable-m38')),
              ),
              matching: find.byType(GestureDetector),
            )
            .first,
      ),
    ).requestFocus();
    await tester.pumpAndSettle();

    await pressShiftAnd(tester, LogicalKeyboardKey.arrowUp);
    expect(selected(), {35, 36});
    expect(threadSelection.count, 1);
  });

  testWidgets('Shift with the arrows means the list that is selecting, '
      'though the other was pressed on last', (tester) async {
    await pumpWithThread(
      tester,
      layout: (room, thread) => Row(
        children: [
          Expanded(child: room),
          Expanded(child: thread),
        ],
      ),
    );
    await startSelecting(tester, 36);
    await tester.tapAt(
      tester.getCenter(
        find.descendant(
          of: find.byKey(const ValueKey('thread')),
          matching: find.byKey(const ValueKey('selectable-m38')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await pressShiftAnd(tester, LogicalKeyboardKey.arrowUp);
    expect(selected(), {35, 36});
  });

  testWidgets('Shift with the arrows leaves a room that a thread covers '
      'alone, even when it began selecting last', (tester) async {
    final threadSelection = await pumpWithThread(
      tester,
      layout: (room, thread) => Stack(
        children: [
          Offstage(child: room),
          thread,
        ],
      ),
    );
    threadSelection.start(_messages[36]);
    await tester.pumpAndSettle();
    await startSelecting(tester, 36);

    await pressShiftAnd(tester, LogicalKeyboardKey.arrowUp);
    expect(selected(), {36});
    expect(threadSelection.selectedMessages.map((message) => message.id), {
      'm35',
      'm36',
    });
  });

  testWidgets('the arrows alone select nothing', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 36);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();

    expect(selected(), {36});
  });

  testWidgets('a long press toggles the row, and going on as a drag selects '
      'the rows it passes', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final from = Offset(_bubbleX, rowY(tester, 37));
    final to = Offset(_bubbleX, rowY(tester, 35));

    final gesture = await tester.startGesture(from);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    expect(selected(), {37, 39});

    await dragTo(tester, gesture, from, to);
    expect(selected(), {35, 36, 37, 39});
    expect(scrollController.offset, 0);
    await gesture.up();
    await tester.pumpAndSettle();

    await tester.longPressAt(Offset(_bubbleX, rowY(tester, 36)));
    await tester.pumpAndSettle();
    expect(selected(), {35, 37, 39});
  });

  testWidgets('the mouse drags a range from anywhere on a row, and a click '
      'still toggles', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 39);
    final from = Offset(_bubbleX, rowY(tester, 38));
    final to = Offset(_bubbleX, rowY(tester, 36));

    final gesture = await tester.startGesture(
      from,
      kind: PointerDeviceKind.mouse,
    );
    await dragTo(tester, gesture, from, to);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(selected(), {36, 37, 38, 39});

    await tester.tapAt(
      Offset(_bubbleX, rowY(tester, 37)),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(selected(), {36, 38, 39});
  });

  testWidgets('scrolling with a trackpad along the check marks scrolls the '
      'list', (tester) async {
    await pumpList(tester);
    await startSelecting(tester, 39);

    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomStart(Offset(_stripX, rowY(tester, 36)));
    await gesture.panZoomUpdate(
      Offset(_stripX, rowY(tester, 36)),
      pan: const Offset(0, 120),
    );
    await gesture.panZoomEnd();
    await tester.pumpAndSettle();

    expect(scrollController.offset, greaterThan(50));
    expect(selected(), {39});
  });
}

/// How far the list scrolls on its own in [duration].
Future<double> _scrolledIn(
  WidgetTester tester,
  ScrollController controller,
  Duration duration,
) async {
  // The first frame only starts the clock of the scrolling.
  await tester.pump();
  final before = controller.offset;
  const frame = Duration(milliseconds: 16);
  for (var elapsed = Duration.zero; elapsed < duration; elapsed += frame) {
    await tester.pump(frame);
  }
  return controller.offset - before;
}
