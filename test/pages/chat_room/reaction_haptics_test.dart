import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

const _menuOpened = 'HapticFeedbackType.mediumImpact';
const _added = 'HapticFeedbackType.lightImpact';
const _removed = 'HapticFeedbackType.selectionClick';

ChatMessage _message({List<ChatMessageReaction> reactions = const []}) =>
    chatMessage(
      eventId: r'$event0',
      body: 'hello',
      timestamp: DateTime(2026, 11, 8),
      reactions: reactions,
    );

void main() {
  late FakeNative native;
  late FakeTimeline timeline;
  late List<Object?> haptics;

  setUp(() {
    haptics = [];
    EmojiPreferences.instance.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            haptics.add(call.arguments);
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    MeteorNative.instanceForTesting = null;
    EmojiPreferences.instance.clear();
  });

  Future<void> openRoom(WidgetTester tester, ChatMessage message) async {
    native = FakeNative(
      responses: {...chatRoomResponses, 'toggle_reaction': true},
    );
    MeteorNative.instanceForTesting = native;
    timeline = FakeTimeline(messages: [message]);
    await pumpChatRoom(
      tester,
      viewSize: const Size(600, 1000),
      roomId: '!haptics:localhost',
      timeline: timeline,
    );
    await tester.pumpAndSettle();
  }

  List<String?> toggledKeys() => [
    for (final args in native.argsOf('toggle_reaction')) args['key'] as String?,
  ];

  testWidgets('reacting from the quick reactions taps once after the menu', (
    tester,
  ) async {
    await openRoom(tester, _message());

    await tester.longPress(find.textContaining('hello'));
    await tester.pumpAndSettle();
    final quickReaction = find.byType(EmojiButton).first;
    final key = tester.widget<EmojiButton>(quickReaction).emoji;
    await tester.tap(quickReaction);
    await tester.pumpAndSettle();

    expect(toggledKeys(), [key]);
    expect(haptics, [_menuOpened, _added]);
  });

  testWidgets('reacting from the emoji picker taps once after the menu', (
    tester,
  ) async {
    await openRoom(tester, _message());

    await tester.longPress(find.textContaining('hello'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.add_reaction_outlined).last);
    await tester.pumpAndSettle();
    final pickerEmoji = find
        .descendant(
          of: find.byType(EmojiPicker),
          matching: find.byType(EmojiButton),
        )
        .first;
    final key = tester.widget<EmojiButton>(pickerEmoji).emoji;
    await tester.tap(pickerEmoji);
    await tester.pumpAndSettle();

    expect(toggledKeys(), [key]);
    expect(haptics, [_menuOpened, _added]);
  });

  testWidgets("joining someone else's reaction chip taps lightly", (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(reactions: const [ChatMessageReaction(key: '🎉', count: 1)]),
    );

    await tester.tap(find.text('🎉'));
    await tester.pumpAndSettle();

    expect(toggledKeys(), ['🎉']);
    expect(haptics, [_added]);
  });

  testWidgets('taking back the own reaction from its chip clicks', (
    tester,
  ) async {
    await openRoom(
      tester,
      _message(
        reactions: const [ChatMessageReaction(key: '🎉', count: 2, isMe: true)],
      ),
    );

    await tester.tap(find.text('🎉'));
    await tester.pumpAndSettle();

    expect(toggledKeys(), ['🎉']);
    expect(haptics, [_removed]);
  });

  testWidgets('reactions arriving from others stay silent', (tester) async {
    await openRoom(tester, _message());

    timeline.replaceMessages([
      _message(reactions: const [ChatMessageReaction(key: '🎉', count: 1)]),
    ]);
    await tester.pumpAndSettle();
    timeline.replaceMessages([
      _message(reactions: const [ChatMessageReaction(key: '🎉', count: 2)]),
    ]);
    await tester.pumpAndSettle();

    expect(find.text('🎉'), findsOneWidget);
    expect(native.commandNames, isNot(contains('toggle_reaction')));
    expect(haptics, isEmpty);
  });
}
