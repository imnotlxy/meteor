import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_background.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/chat_backgrounds.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/chat_background.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

void main() {
  late Directory dataDir;
  final store = ChatBackgroundStore.instance;

  setUp(() async {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    dataDir = await Directory.systemTemp.createTemp('chat_background_labels');
    await store.reload(directory: () async => dataDir.path);
  });
  tearDown(() async {
    store.clear();
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  testWidgets('sender names and system events sit right on the background', (
    tester,
  ) async {
    await tester.runAsync(
      () => store.setAccountBackground(
        const PresetChatBackground(ChatBackgroundPreset.primary),
      ),
    );
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(
      messages: [
        ChatMessage(
          id: 'hello',
          eventId: r'$hello',
          senderId: '@erin:localhost',
          senderName: 'Erin',
          body: 'Hello',
          timestamp: DateTime(2026, 1, 1, 10),
        ),
        ChatMessage(
          id: 'joined',
          eventId: r'$joined',
          senderId: '@frank:localhost',
          senderName: 'Frank',
          body: 'Frank joined the room',
          timestamp: DateTime(2026, 1, 1, 10, 1),
          content: const RoomEventContent(
            RoomEvent(
              kind: RoomEventKind.memberJoined,
              senderName: 'Frank',
              targetName: 'Frank',
            ),
          ),
        ),
      ],
    );
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: '!labels:localhost',
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));

    for (final label in [
      find.text('Erin'),
      find.text('Frank joined the room', findRichText: true),
    ]) {
      expect(label, findsOneWidget);
      expect(
        find.ancestor(
          of: label,
          matching: find.byType(ChatBackgroundLabelBackdrop),
        ),
        findsNothing,
      );
      expect(
        find.ancestor(of: label, matching: find.byType(ChatBackgroundLayer)),
        findsOneWidget,
      );
    }
  });
}
