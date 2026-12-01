import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/chat_sounds.dart';

import '../support/builders.dart';

ChatMessage _message(
  String id, {
  bool isMe = false,
  String? transactionId,
  ChatMessageSendState? sendState,
  bool isHighlighted = false,
  MessageContent content = TextContent.text,
  String body = 'hi',
}) => chatMessage(
  id: id,
  eventId: transactionId == null ? '\$$id' : null,
  senderId: isMe ? '@me:example.org' : '@other:example.org',
  senderName: isMe ? 'Me' : 'Other',
  body: body,
  content: content,
  timestamp: DateTime.utc(2026, 11, 13),
  isMe: isMe,
  isHighlighted: isHighlighted,
  transactionId: transactionId,
  sendState: sendState,
);

ChatMessage _localEcho(String id, {ChatMessageSendState? sendState}) =>
    _message(id, isMe: true, transactionId: id, sendState: sendState);

class _FakeOutput implements ChatSoundOutput {
  final played = <ChatSound>[];
  var prepared = 0;
  var disposed = false;

  @override
  void prepare() => prepared++;

  @override
  void play(ChatSound sound) => played.add(sound);

  @override
  void dispose() => disposed = true;
}

void main() {
  group('chatSoundCueOf', () {
    final a = _message('a');
    final b = _message('b');

    test('sounds sent once the server echoes a message of this device', () {
      expect(
        chatSoundCueOf(
          [a, _localEcho('t1', sendState: ChatMessageSendState.sending)],
          [a, _message('t1', isMe: true)],
        ),
        (sound: ChatSound.send, isMention: false),
      );
    });

    test('an echo acknowledged but not yet synced is not sent yet', () {
      expect(
        chatSoundCueOf(
          [a, _localEcho('t1', sendState: ChatMessageSendState.sending)],
          [a, _localEcho('t1')],
        ),
        isNull,
      );
    });

    test('the local echo appearing is silent', () {
      expect(
        chatSoundCueOf(
          [a],
          [a, _localEcho('t1', sendState: ChatMessageSendState.sending)],
        ),
        isNull,
      );
    });

    test("the user's message from another device is silent", () {
      expect(chatSoundCueOf([a], [a, _message('c', isMe: true)]), isNull);
    });

    test("someone else's message at the bottom is received", () {
      expect(chatSoundCueOf([a], [a, b]), (
        sound: ChatSound.receive,
        isMention: false,
      ));
    });

    test('one sound for several messages, a mention among them', () {
      expect(
        chatSoundCueOf(
          [a],
          [a, b, _message('c', isHighlighted: true), _message('d')],
        ),
        (sound: ChatSound.receive, isMention: true),
      );
    });

    for (final sendState in [
      ChatMessageSendState.sending,
      ChatMessageSendState.waiting,
      ChatMessageSendState.failed,
    ]) {
      test(
        "someone else's message above a ${sendState.name} echo is received",
        () {
          final echo = _localEcho('t1', sendState: sendState);
          expect(chatSoundCueOf([a, echo], [a, b, echo]), (
            sound: ChatSound.receive,
            isMention: false,
          ));
        },
      );
    }

    test('a timeline of local echoes alone has no news', () {
      final echo = _localEcho('t1', sendState: ChatMessageSendState.failed);
      expect(chatSoundCueOf([echo], [b, echo]), isNull);
    });

    test('history coming in above is silent', () {
      expect(chatSoundCueOf([b], [a, b]), isNull);
    });

    test('a timeline that showed nothing yet has no news', () {
      expect(chatSoundCueOf([], [a, b]), isNull);
    });

    test('a timeline sharing nothing with the one before has no news', () {
      expect(chatSoundCueOf([a], [b, _message('c')]), isNull);
    });

    test('system lines are silent', () {
      final deleted = _message(
        'c',
        content: const RedactedContent(ChatRedaction()),
      );
      expect(chatSoundCueOf([a], [a, deleted]), isNull);
    });

    test('a message changing in place is silent', () {
      expect(
        chatSoundCueOf([a, b], [a, _message('b', body: 'edited')]),
        isNull,
      );
    });

    test('the user sending wins over a message arriving with it', () {
      expect(
        chatSoundCueOf(
          [a, _localEcho('t1', sendState: ChatMessageSendState.sending)],
          [a, _message('t1', isMe: true), b],
        ),
        (sound: ChatSound.send, isMention: false),
      );
    });
  });

  group('ChatSounds', () {
    late Directory dataDir;
    late AppSettingsController settings;
    late _FakeOutput output;
    late Duration now;
    var occupied = false;

    const receive = (sound: ChatSound.receive, isMention: false);
    const mention = (sound: ChatSound.receive, isMention: true);
    const send = (sound: ChatSound.send, isMention: false);

    setUp(() async {
      dataDir = Directory.systemTemp.createTempSync('chat_sounds');
      settings = AppSettingsController(dataDir: dataDir.path);
      await settings.load();
      output = _FakeOutput();
      now = Duration.zero;
      occupied = false;
    });

    tearDown(() {
      settings.dispose();
      dataDir.deleteSync(recursive: true);
    });

    ChatSounds sounds() => ChatSounds(
      settings: settings,
      output: output,
      isOccupied: () => occupied,
      elapsed: () => now,
    );

    test('loads the sounds ahead and lets them go', () {
      final chatSounds = sounds();
      expect(output.prepared, 1);
      chatSounds.dispose();
      expect(output.disposed, isTrue);
    });

    test('plays in front, in a room that notifies of everything', () {
      sounds()
        ..cue(receive, roomMode: RoomNotificationMode.allMessages)
        ..cue(send, roomMode: RoomNotificationMode.allMessages);
      expect(output.played, [ChatSound.receive]);
    });

    test('keeps a second of quiet between sounds', () {
      final chatSounds = sounds()
        ..cue(receive, roomMode: RoomNotificationMode.allMessages);
      now = const Duration(milliseconds: 600);
      chatSounds.cue(send, roomMode: RoomNotificationMode.allMessages);
      now = ChatSounds.minimumGap;
      chatSounds.cue(send, roomMode: RoomNotificationMode.allMessages);
      expect(output.played, [ChatSound.receive, ChatSound.send]);
    });

    test('is quiet once the user turned the sounds off', () async {
      await settings.setPlayChatSounds(false);
      sounds().cue(receive, roomMode: RoomNotificationMode.allMessages);
      expect(output.played, isEmpty);
    });

    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      test('leaves a ${state.name} app to the notifications', () {
        final chatSounds = sounds()..setLifecycle(state);
        chatSounds.cue(receive, roomMode: RoomNotificationMode.allMessages);
        expect(output.played, isEmpty);
        chatSounds
          ..setLifecycle(AppLifecycleState.resumed)
          ..cue(receive, roomMode: RoomNotificationMode.allMessages);
        expect(output.played, [ChatSound.receive]);
      });
    }

    test('is quiet while a page records', () {
      final first = Object();
      final second = Object();
      final chatSounds = sounds()
        ..setRecording(first, recording: true)
        ..setRecording(second, recording: true)
        ..setRecording(first, recording: false)
        ..cue(send, roomMode: RoomNotificationMode.allMessages);
      expect(output.played, isEmpty);
      chatSounds
        ..setRecording(second, recording: false)
        ..cue(send, roomMode: RoomNotificationMode.allMessages);
      expect(output.played, [ChatSound.send]);
    });

    test('is quiet during a call, a ring or behind the lock', () {
      occupied = true;
      final chatSounds = sounds()
        ..cue(send, roomMode: RoomNotificationMode.allMessages);
      expect(output.played, isEmpty);
      occupied = false;
      chatSounds.cue(send, roomMode: RoomNotificationMode.allMessages);
      expect(output.played, [ChatSound.send]);
    });

    test('is quiet in a muted room, the own messages too', () {
      sounds()
        ..cue(mention, roomMode: RoomNotificationMode.mute)
        ..cue(send, roomMode: RoomNotificationMode.mute);
      expect(output.played, isEmpty);
    });

    test('sounds only mentions and own messages of a mentions room', () {
      final chatSounds = sounds()
        ..cue(receive, roomMode: RoomNotificationMode.mentionsOnly)
        ..cue(mention, roomMode: RoomNotificationMode.mentionsOnly);
      now = ChatSounds.minimumGap;
      chatSounds.cue(send, roomMode: RoomNotificationMode.mentionsOnly);
      expect(output.played, [ChatSound.receive, ChatSound.send]);
    });

    test('a cue kept quiet does not hold back the next one', () {
      sounds()
        ..cue(receive, roomMode: RoomNotificationMode.mute)
        ..cue(receive, roomMode: RoomNotificationMode.allMessages);
      expect(output.played, [ChatSound.receive]);
    });
  });
}
