import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/event_source_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!group:localhost';
const _eventId = r'$target';

const _encryptedJson = '{\n  "type": "m.room.encrypted",\n  "content": {}\n}';
const _decryptedJson = '{\n  "type": "m.room.message",\n  "body": "hi"\n}';

Map<String, Object?> _source({
  String? decryptedJson,
  Map<String, Object?>? decryptionFailure,
}) => {
  'eventId': _eventId,
  'roomId': _roomId,
  'sender': '@erin:localhost',
  'timestampMillis': 1767261600000,
  'json': _encryptedJson,
  'decryptedJson': decryptedJson,
  'decryptionFailure': decryptionFailure,
};

final _message = ChatMessage(
  id: 'target',
  eventId: _eventId,
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: 'Lunch at noon?',
  timestamp: DateTime(2026, 1, 1, 10),
);

final _viewSource = find.text('View source');

void main() {
  late FakeNative native;
  late List<String> copied;

  setUp(() {
    native = FakeNative(
      responses: {
        ...chatRoomResponses,
        'user_presence': FakeNative.notFaked,
        'user_presences': FakeNative.notFaked,
        'event_source': _source(decryptedJson: _decryptedJson),
      },
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  void recordClipboard(WidgetTester tester) {
    copied = [];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
  }

  Future<void> pumpApp(
    WidgetTester tester,
    Widget home, {
    Size size = const Size(1200, 900),
    bool developerOptions = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    if (developerOptions) {
      await tester.runAsync(() => settings.setDeveloperOptionsEnabled(true));
    }
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: home,
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> openRoom(
    WidgetTester tester, {
    required Size size,
    required bool developerOptions,
  }) => pumpApp(
    tester,
    ChatRoomPage(
      roomId: _roomId,
      roomName: 'Lounge',
      timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
          FakeTimeline(messages: [_message]),
    ),
    size: size,
    developerOptions: developerOptions,
  );

  final layouts = {
    'wide, by right click': (
      size: const Size(1200, 900),
      open: (WidgetTester tester, Finder target) => tester.tap(
        target,
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      ),
    ),
    'narrow, by long press': (
      size: const Size(400, 800),
      open: (WidgetTester tester, Finder target) => tester.longPress(target),
    ),
  };

  for (final MapEntry(key: layout, value: (:size, :open)) in layouts.entries) {
    Future<void> openMore(WidgetTester tester) async {
      await open(tester, find.textContaining('Lunch at noon?'));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('More'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    group(layout, () {
      testWidgets('the menu is unchanged without developer options', (
        tester,
      ) async {
        await openRoom(tester, size: size, developerOptions: false);

        await openMore(tester);

        expect(find.text('Copy link'), findsOneWidget);
        expect(_viewSource, findsNothing);
      });

      testWidgets('developer options add "View source", which opens it', (
        tester,
      ) async {
        await openRoom(tester, size: size, developerOptions: true);

        await openMore(tester);
        await tester.tap(_viewSource);
        await tester.pumpAndSettle();

        expect(find.byType(EventSourcePage), findsOneWidget);
        expect(native.argsOf('event_source'), [
          {'roomId': _roomId, 'eventId': _eventId},
        ]);
        expect(find.text(_encryptedJson), findsOneWidget);
      });
    });
  }

  group('the page', () {
    Future<void> openPage(WidgetTester tester) => pumpApp(
      tester,
      const EventSourcePage(roomId: _roomId, eventId: _eventId),
      size: const Size(800, 1600),
    );

    testWidgets('shows the facts and both events of a decrypted one', (
      tester,
    ) async {
      await openPage(tester);

      expect(find.text(_eventId), findsOneWidget);
      expect(find.text(_roomId), findsOneWidget);
      expect(find.text('@erin:localhost'), findsOneWidget);
      expect(find.textContaining('1767261600000'), findsOneWidget);
      expect(find.text('Encrypted event'), findsOneWidget);
      expect(find.text(_encryptedJson), findsOneWidget);
      expect(find.text('Decrypted event'), findsOneWidget);
      expect(find.text(_decryptedJson), findsOneWidget);
      expect(find.text('Not decrypted'), findsNothing);
    });

    testWidgets('shows only the ciphertext and why it stays so', (
      tester,
    ) async {
      native.responses['event_source'] = _source(
        decryptionFailure: {'kind': 'withheld', 'code': 'm.unverified'},
      );
      await openPage(tester);

      expect(find.text(_encryptedJson), findsOneWidget);
      expect(find.text('Decrypted event'), findsNothing);
      expect(find.text('Not decrypted'), findsOneWidget);
      expect(
        find.text("The sender's device withheld the key (m.unverified)."),
        findsOneWidget,
      );
    });

    testWidgets('names the missing session', (tester) async {
      native.responses['event_source'] = _source(
        decryptionFailure: {'kind': 'missingKey', 'sessionId': 'S1'},
      );
      await openPage(tester);

      expect(
        find.text(
          "This device does not have the key of this message's session S1.",
        ),
        findsOneWidget,
      );
    });

    testWidgets('a clear event is shown as just the event', (tester) async {
      native.responses['event_source'] = {..._source(), 'json': _decryptedJson};
      await openPage(tester);

      expect(find.text('Event'), findsOneWidget);
      expect(find.text('Encrypted event'), findsNothing);
      expect(find.text(_decryptedJson), findsOneWidget);
    });

    testWidgets('copies the event ID and each JSON', (tester) async {
      recordClipboard(tester);
      await openPage(tester);

      await tester.tap(find.byTooltip('Copy event ID'));
      await tester.pump();
      expect(find.text('Event ID copied'), findsOneWidget);
      final copyJson = find.byTooltip('Copy JSON');
      await tester.tap(copyJson.first);
      await tester.pump();
      await tester.tap(copyJson.last);
      await tester.pump();

      expect(copied, [_eventId, _encryptedJson, _decryptedJson]);
    });

    testWidgets('the JSON is in the monospace font and not italic', (
      tester,
    ) async {
      await openPage(tester);

      final json = tester.widget<SelectableText>(
        find.widgetWithText(SelectableText, _encryptedJson),
      );
      expect(json.style?.fontFamily, 'monospace');
      expect(json.style?.fontStyle, isNot(FontStyle.italic));
    });
  });
}
