import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _keyboardHeight = 400.0;
const _menuGap = 8.0;

Future<void> _openRoom(
  WidgetTester tester, {
  required Size screen,
  List<ChatMessage> messages = const [],
}) async {
  MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
  addTearDown(() => MeteorNative.instanceForTesting = null);
  tester.view.physicalSize = screen;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChatRoomPage(
          roomId: '!attach-menu:localhost',
          roomName: 'Room',
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              FakeTimeline(messages: messages),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final _attachButton = find.byIcon(Icons.add);

Rect _menuRect(WidgetTester tester) => tester.getRect(
  find.ancestor(of: find.text('Poll'), matching: find.byType(IntrinsicWidth)),
);

void _expectMenuAttached(WidgetTester tester) {
  final button = tester.getRect(
    find.ancestor(of: _attachButton, matching: find.byType(IconButton)),
  );
  final menu = _menuRect(tester);
  expect(menu.left, moreOrLessEquals(button.left));
  expect(menu.bottom, moreOrLessEquals(button.top - _menuGap));
}

void main() {
  testWidgets('the attach menu stays on the + button as the keyboard closes', (
    tester,
  ) async {
    await _openRoom(tester, screen: const Size(600, 1000));
    tester.view.viewInsets = const FakeViewPadding(bottom: _keyboardHeight);
    await tester.pumpAndSettle();
    final buttonTopWithKeyboard = tester.getRect(_attachButton).top;

    await tester.tap(_attachButton);
    await tester.pumpAndSettle();
    _expectMenuAttached(tester);

    for (var inset = _keyboardHeight - 100; inset >= 0; inset -= 100) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump();
      _expectMenuAttached(tester);
    }
    await tester.pumpAndSettle();
    expect(
      tester.getRect(_attachButton).top,
      moreOrLessEquals(buttonTopWithKeyboard + _keyboardHeight),
    );
    _expectMenuAttached(tester);

    await tester.tapAt(const Offset(590, 10));
    await tester.pumpAndSettle();
    expect(find.text('Poll'), findsNothing);
  });

  testWidgets(
    'a menu pushed down by a too short space above the keyboard settles on '
    'the + button once the keyboard closes',
    (tester) async {
      await _openRoom(tester, screen: const Size(360, 640));
      tester.view.viewInsets = const FakeViewPadding(bottom: 340);
      await tester.pumpAndSettle();
      await tester.tap(_attachButton);
      await tester.pumpAndSettle();
      final buttonTop = tester.getRect(_attachButton).top;
      expect(_menuRect(tester).bottom, greaterThan(buttonTop - _menuGap));

      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      _expectMenuAttached(tester);
    },
  );

  testWidgets('the message menu stays on its bubble as the keyboard closes', (
    tester,
  ) async {
    await _openRoom(
      tester,
      screen: const Size(600, 1000),
      messages: [_helloMessage],
    );
    tester.view.viewInsets = const FakeViewPadding(bottom: _keyboardHeight);
    await tester.pumpAndSettle();
    final bubbleTopWithKeyboard = _bubbleRect(tester).top;

    await tester.longPress(find.textContaining('hello'));
    await tester.pumpAndSettle();
    final menuFromBubble = _menuOffsetFromBubble(tester);

    for (var inset = _keyboardHeight - 100; inset >= 0; inset -= 100) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump();
      expect(_menuOffsetFromBubble(tester), menuFromBubble);
    }
    await tester.pumpAndSettle();
    expect(_bubbleRect(tester).top, greaterThan(bubbleTopWithKeyboard));
    expect(_menuOffsetFromBubble(tester), menuFromBubble);
  });

  testWidgets(
    'more reactions opens where it would have without the keyboard after '
    'the bubble moved',
    (tester) async {
      await _openRoom(
        tester,
        screen: const Size(600, 1000),
        messages: [_helloMessage],
      );

      await tester.longPress(find.textContaining('hello'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.add_reaction_outlined).last);
      await tester.pumpAndSettle();
      final pickerWithoutKeyboard = _pickerRect(tester);
      await tester.tapAt(const Offset(590, 10));
      await tester.pumpAndSettle();
      expect(find.byType(EmojiPicker), findsNothing);

      tester.view.viewInsets = const FakeViewPadding(bottom: _keyboardHeight);
      await tester.pumpAndSettle();
      await tester.longPress(find.textContaining('hello'));
      await tester.pumpAndSettle();
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.add_reaction_outlined).last);
      await tester.pumpAndSettle();

      expect(_pickerRect(tester), pickerWithoutKeyboard);
    },
  );
}

final _helloMessage = ChatMessage(
  id: 'id0',
  eventId: r'$event0',
  senderId: '@bob:localhost',
  senderName: 'bob',
  body: 'hello',
  timestamp: DateTime(2026, 11, 3),
);

Rect _pickerRect(WidgetTester tester) => tester.getRect(
  find
      .ancestor(of: find.byType(EmojiPicker), matching: find.byType(Material))
      .first,
);

Rect _bubbleRect(WidgetTester tester) => tester.getRect(
  find
      .ancestor(
        of: find.textContaining('hello'),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector && widget.onLongPressStart != null,
        ),
      )
      .first,
);

Offset _menuOffsetFromBubble(WidgetTester tester) {
  final menu = tester.getRect(
    find
        .ancestor(of: find.text('Reply'), matching: find.byType(Material))
        .first,
  );
  return menu.topLeft - _bubbleRect(tester).topLeft;
}
