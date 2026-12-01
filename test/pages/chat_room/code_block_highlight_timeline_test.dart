import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/message_documents.dart';

const _roomId = '!code:localhost';

ChatMessage _codeMessage(String id, String code) => ChatMessage(
  id: id,
  eventId: '\$$id',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: code,
  formattedBody: '<pre><code class="language-rust">$code\n</code></pre>\n',
  timestamp: DateTime(2026, 1, 1, 10),
);

void main() {
  readHtmlWithoutDocuments();
  late Directory dataDir;

  setUp(() async {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    dataDir = await Directory.systemTemp.createTemp('meteor_code_test');
  });
  tearDown(() async {
    clearChatRoomCaches();
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  /// Whether a piece of text on screen is nothing but [token], as the
  /// tokens of highlighted code are.
  bool hasTokenSpan(WidgetTester tester, String token) {
    var found = false;
    for (final richText in tester.widgetList<RichText>(find.byType(RichText))) {
      richText.text.visitChildren((span) {
        found = found || span is TextSpan && span.text == token;
        return !found;
      });
    }
    return found;
  }

  /// Draws frames until [code] is on screen and returns how many it took.
  Future<int> pumpUntilShown(WidgetTester tester, String code) async {
    final shown = find.textContaining(code, findRichText: true);
    for (var frames = 1; frames <= 10; frames++) {
      await tester.pump();
      if (shown.evaluate().isNotEmpty) {
        return frames;
      }
    }
    fail('$code was never shown');
  }

  testWidgets('the code of messages in the timeline is colored in the first '
      'frame that shows it', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(
      messages: [_codeMessage('first', 'let first = 41;')],
    );
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    if (find
        .textContaining('let first = 41;', findRichText: true)
        .evaluate()
        .isEmpty) {
      await pumpUntilShown(tester, 'let first = 41;');
    }
    expect(hasTokenSpan(tester, '41'), isTrue);

    timeline.replaceMessages([
      ...timeline.messages,
      _codeMessage('second', 'let second = 42;'),
    ]);
    await pumpUntilShown(tester, 'let second = 42;');
    expect(hasTokenSpan(tester, '42'), isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
