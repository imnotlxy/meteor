import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/chat_sounds.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

const _roomId = '!sounds:localhost';

ChatMessage _message(
  String id, {
  required int minute,
  bool isMe = false,
  String? transactionId,
  ChatMessageSendState? sendState,
}) => ChatMessage(
  id: id,
  eventId: transactionId == null ? '\$$id' : null,
  senderId: isMe ? '@me:localhost' : '@bob:localhost',
  senderName: isMe ? 'Me' : 'Bob',
  body: 'Message $id',
  timestamp: DateTime(2026, 1, 1, 10, minute),
  isMe: isMe,
  transactionId: transactionId,
  sendState: sendState,
);

class _FakeOutput implements ChatSoundOutput {
  final played = <ChatSound>[];

  @override
  void prepare() {}

  @override
  void play(ChatSound sound) => played.add(sound);

  @override
  void dispose() {}
}

void main() {
  late Directory dataDir;
  late AppSettingsController settings;
  late _FakeOutput output;
  late Duration now;

  setUp(() async {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    dataDir = await Directory.systemTemp.createTemp('meteor_chat_sounds');
    output = _FakeOutput();
    now = Duration.zero;
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  Future<void> openRoom(
    WidgetTester tester, {
    required FakeTimeline live,
    FakeTimeline? focused,
    String? initialJumpEventId,
  }) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: ChatSoundsScope(
          sounds: ChatSounds(
            settings: settings,
            output: output,
            isOccupied: () => false,
            elapsed: () => now,
          ),
          child: MaterialApp(
            localizationsDelegates: appLocalizationsDelegates,
            supportedLocales: appSupportedLocales,
            home: ChatRoomPage(
              roomId: _roomId,
              roomName: 'Room',
              initialJumpEventId: initialJumpEventId,
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                  focusedEventId == null ? live : focused!,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('opening the room is silent, news in it sounds', (tester) async {
    final first = _message('a', minute: 0);
    final live = FakeTimeline(messages: [first]);
    await openRoom(tester, live: live);
    expect(output.played, isEmpty);

    final echo = _message(
      't1',
      minute: 1,
      isMe: true,
      transactionId: 't1',
      sendState: ChatMessageSendState.sending,
    );
    live.replaceMessages([first, echo]);
    // The local echo's progress spins until it is sent.
    await tester.pump(const Duration(milliseconds: 500));
    expect(output.played, isEmpty, reason: 'only the local echo so far');

    final sent = _message('t1', minute: 1, isMe: true);
    live.replaceMessages([first, sent]);
    await tester.pumpAndSettle();
    expect(output.played, [ChatSound.send]);

    now = ChatSounds.minimumGap;
    live.replaceMessages([first, sent, _message('b', minute: 2)]);
    await tester.pumpAndSettle();
    expect(output.played, [ChatSound.send, ChatSound.receive]);
  });

  testWidgets('a page over the room keeps it quiet, also once it is gone', (
    tester,
  ) async {
    final first = _message('a', minute: 0);
    final live = FakeTimeline(messages: [first]);
    await openRoom(tester, live: live);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
    );
    await tester.pumpAndSettle();

    final covered = _message('b', minute: 1);
    live.replaceMessages([first, covered]);
    await tester.pumpAndSettle();
    expect(output.played, isEmpty, reason: 'the room is covered');

    navigator.pop();
    await tester.pumpAndSettle();
    expect(output.played, isEmpty, reason: 'nothing sounds late');

    live.replaceMessages([first, covered, _message('c', minute: 2)]);
    await tester.pumpAndSettle();
    expect(output.played, [ChatSound.receive]);
  });

  testWidgets('news of the live timeline sounds while a focused one is shown', (
    tester,
  ) async {
    final old = _message('old', minute: 0);
    final latest = _message('latest', minute: 5);
    final live = FakeTimeline(messages: [latest]);
    final focused = FakeTimeline(messages: [old], focusedEventId: r'$old');
    await openRoom(
      tester,
      live: live,
      focused: focused,
      initialJumpEventId: r'$old',
    );
    expect(find.textContaining('Message old'), findsOneWidget);

    live.replaceMessages([latest, _message('new', minute: 6)]);
    await tester.pumpAndSettle();
    expect(output.played, [ChatSound.receive]);
    expect(find.textContaining('Message new'), findsNothing);
  });
}
