import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/app_harness.dart';
import '../../support/builders.dart';
import '../../support/fake_native.dart';

const _roomId = '!edited:localhost';

/// Answers what the chat room page asks for when it opens, and records the
/// commands that act on the send queue.
class _QueueNative extends FakeNative {
  _QueueNative() : super(responses: chatRoomResponses);

  final queueCommands = <(String, Object?)>[];

  @override
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    if (name == 'retry_message' || name == 'discard_unsent_message') {
      queueCommands.add((name, args['transactionId']));
    }
    return super.onCommand(name, args, payload);
  }
}

final _edited = chatMessage(
  id: 'edited',
  eventId: r'$edited',
  senderId: '@me:localhost',
  senderName: 'Me',
  body: 'after',
  isMe: true,
  isEdited: true,
  timestamp: DateTime(2026, 1, 1, 10),
  failedChange: const ChatFailedChange(
    transactionId: 'edit',
    failure: ChatSendFailureIdentityChanged([
      ChangedIdentity(userId: '@bob:localhost', displayName: 'Bob'),
    ]),
  ),
);

void main() {
  late Directory dataDir;
  late _QueueNative native;

  setUp(() async {
    native = _QueueNative();
    MeteorNative.instanceForTesting = native;
    dataDir = await Directory.systemTemp.createTemp('meteor_failed_change');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  Future<void> showEdited(WidgetTester tester) async {
    useViewSize(tester, const Size(600, 900));
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    await pumpChatRoom(
      tester,
      roomId: _roomId,
      messages: [_edited],
      settings: settings,
      locale: const Locale('en'),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('an edit held back shows on its message and is retried there', (
    tester,
  ) async {
    await showEdited(tester);

    await tester.tap(find.text("Not sent: Bob's identity has changed"));
    await tester.pumpAndSettle();
    expect(find.text('Review Bob'), findsOne);
    expect(find.text('Delete'), findsNothing);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(native.queueCommands, [('retry_message', 'edit')]);
  });

  testWidgets('discarding an edit held back drops the edit alone', (
    tester,
  ) async {
    await showEdited(tester);

    await tester.tap(find.text("Not sent: Bob's identity has changed"));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard change'));
    await tester.pumpAndSettle();

    expect(native.queueCommands, [('discard_unsent_message', 'edit')]);
  });
}
