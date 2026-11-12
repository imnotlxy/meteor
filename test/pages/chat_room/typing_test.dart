import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!typing:localhost';
const _otherRoomId = '!other:localhost';

class _FakeNative extends FakeNative {
  _FakeNative() : super(responses: chatRoomResponses) {
    responses['typing_users'] = (Map<String, Object?> args) =>
        _typingJson(args['roomId']! as String, initialTyping);
  }

  List<String> initialTyping = [];

  List<String> get typingNotices => [
    for (final args in argsOf('send_typing_notice'))
      '${args['roomId']} ${args['typing']}',
  ];

  void pushTyping(String roomId, List<String> names) =>
      emit('typing_users', _typingJson(roomId, names));

  Map<String, Object?> _typingJson(String roomId, List<String> names) => {
    'roomId': roomId,
    'users': [
      for (final name in names)
        {'userId': '@$name:localhost', 'displayName': name},
    ],
  };
}

List<ChatMessage> _timelineMessages() => [
  ChatMessage(
    id: 'id0',
    eventId: r'$event0',
    senderId: '@bob:localhost',
    senderName: 'bob',
    body: 'hello',
    timestamp: DateTime(2026, 10, 30, 12),
  ),
];

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpRoom(
    WidgetTester tester, {
    String roomId = _roomId,
    String? threadRootEventId,
  }) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // The typing dots hop for as long as someone types, so nothing would
    // settle while they do.
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            key: ValueKey((roomId, threadRootEventId)),
            roomId: roomId,
            roomName: 'Room',
            threadRootEventId: threadRootEventId,
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(messages: _timelineMessages()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('shows who is typing in the room until the list empties', (
    tester,
  ) async {
    native.initialTyping = ['alice'];
    await pumpRoom(tester);
    expect(find.text('alice is typing'), findsOneWidget);

    native.pushTyping(_roomId, ['alice', 'bob']);
    await tester.pumpAndSettle();
    expect(find.text('alice and bob are typing'), findsOneWidget);

    native.pushTyping(_roomId, ['alice', 'bob', 'carol', 'dave']);
    await tester.pumpAndSettle();
    expect(find.text('alice, bob, and 2 more are typing'), findsOneWidget);

    native.pushTyping(_otherRoomId, ['erin']);
    await tester.pumpAndSettle();
    expect(find.textContaining('erin'), findsNothing);

    native.pushTyping(_roomId, []);
    await tester.pumpAndSettle();
    expect(find.textContaining('typing'), findsNothing);
  });

  testWidgets('a thread view shows no room-wide typing', (tester) async {
    native.initialTyping = ['alice'];
    await pumpRoom(tester, threadRootEventId: r'$event0');
    native.pushTyping(_roomId, ['bob']);
    await tester.pumpAndSettle();
    expect(find.textContaining('typing'), findsNothing);
  });

  testWidgets('switching rooms drops the previous room\'s typing', (
    tester,
  ) async {
    await pumpRoom(tester);
    native.pushTyping(_roomId, ['alice']);
    await tester.pumpAndSettle();
    expect(find.text('alice is typing'), findsOneWidget);

    await pumpRoom(tester, roomId: _otherRoomId);
    expect(find.textContaining('typing'), findsNothing);
  });

  testWidgets('typing in the composer notifies the room until it is sent', (
    tester,
  ) async {
    await pumpRoom(tester);
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();
    expect(native.typingNotices, ['$_roomId true']);

    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
    expect(native.typingNotices, ['$_roomId true', '$_roomId false']);
  });

  testWidgets('leaving the room withdraws the typing notice', (tester) async {
    await pumpRoom(tester);
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pump();

    await pumpRoom(tester, roomId: _otherRoomId);
    expect(native.typingNotices, ['$_roomId true', '$_roomId false']);
  });
}
