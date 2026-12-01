import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

const _roomId = '!deleted:localhost';

final _messages = [
  chatMessage(
    id: 'kept',
    eventId: r'$kept',
    senderName: 'Bob',
    body: 'Still here',
    timestamp: DateTime(2026, 1, 1, 10),
  ),
  chatMessage(
    id: 'moderated',
    eventId: r'$moderated',
    senderName: 'Bob',
    content: const RedactedContent(
      ChatRedaction(
        redactedById: '@carol:localhost',
        redactedByName: 'Carol',
        reason: 'Spam',
      ),
    ),
    timestamp: DateTime(2026, 1, 1, 10, 1),
  ),
  chatMessage(
    id: 'reply',
    eventId: r'$reply',
    senderId: '@dave:localhost',
    senderName: 'Dave',
    body: 'What did Bob say?',
    replyToEventId: r'$moderated',
    timestamp: DateTime(2026, 1, 1, 10, 2),
  ),
];

void main() {
  late Directory dataDir;

  setUp(() async {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    dataDir = await Directory.systemTemp.createTemp('meteor_deleted_test');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  testWidgets('the setting hides and shows deleted messages right away', (
    tester,
  ) async {
    useViewSize(tester, const Size(600, 900));
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(messages: _messages);
    await pumpChatRoom(
      tester,
      roomId: _roomId,
      timeline: timeline,
      settings: settings,
    );
    await tester.pumpAndSettle();

    const note = "Carol deleted Bob's message. Reason: Spam";
    expect(find.textContaining(note), findsOneWidget);
    expect(find.text('Message deleted'), findsOneWidget);

    final readsBeforeToggle = timeline.reads;
    unawaited(settings.setShowDeletedMessages(false));
    await tester.pumpAndSettle();

    expect(find.textContaining(note), findsNothing);
    expect(find.textContaining('Still here'), findsOneWidget);
    expect(
      find.text('Message deleted'),
      findsOneWidget,
      reason: 'a reply still quotes the hidden message as deleted',
    );
    expect(find.text('Message not loaded'), findsNothing);

    unawaited(settings.setShowDeletedMessages(true));
    await tester.pumpAndSettle();

    expect(find.textContaining(note), findsOneWidget);
    expect(
      timeline.reads,
      readsBeforeToggle,
      reason: 'the shown timeline is filtered without reading it again',
    );
  });

  testWidgets('a hidden deleted message arriving later updates the reply that '
      'quotes it', (tester) async {
    useViewSize(tester, const Size(600, 900));
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    await tester.runAsync(() => settings.setShowDeletedMessages(false));
    final timeline = FakeTimeline(messages: [_messages[0], _messages[2]]);
    await pumpChatRoom(
      tester,
      roomId: _roomId,
      timeline: timeline,
      settings: settings,
    );
    // The missing quote keeps a loading indicator spinning, so the frames
    // are pumped rather than settled.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Message deleted'), findsNothing);

    timeline.replaceMessages(_messages);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.textContaining('Carol deleted'), findsNothing);
    expect(find.text('Message deleted'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
