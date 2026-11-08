import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_timeline.dart';

const _roomId = '!edited:localhost';

/// Answers what the chat room page asks for when it opens, and records the
/// commands that act on the send queue.
class _QueueNative extends MeteorNative {
  _QueueNative() : super.forTesting();

  final queueCommands = <(String, Object?)>[];

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    if (name == 'retry_message' || name == 'discard_unsent_message') {
      queueCommands.add((name, args['transactionId']));
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'knock_requests' => jsonEncode({
          'roomId': args['roomId'],
          'requests': <Object>[],
        }),
        'own_membership' => jsonEncode({
          'roomId': args['roomId'],
          'membership': 'joined',
        }),
        'pinned_messages' => jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'room_identity_warnings' => jsonEncode({
          'roomId': args['roomId'],
          'warnings': <Object>[],
        }),
        'typing_users' => jsonEncode({
          'roomId': args['roomId'],
          'users': <Object>[],
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

final _edited = ChatMessage(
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
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(messages: [_edited]),
          ),
        ),
      ),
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
