import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

const _roomId = '!typing:localhost';
const _otherRoomId = '!other:localhost';

/// Pushes `typing_users` events on demand, answers `typing_users` with
/// [initialTyping] and records the typing notices sent.
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final List<String> typingNotices = [];
  List<String> initialTyping = [];

  @override
  Stream<NativeEvent> get events => _events.stream;

  void pushTyping(String roomId, List<String> names) => _events.add(
    NativeEvent(name: 'typing_users', payload: _typingJson(roomId, names)),
  );

  Map<String, Object?> _typingJson(String roomId, List<String> names) => {
    'roomId': roomId,
    'users': [
      for (final name in names)
        {'userId': '@$name:localhost', 'displayName': name},
    ],
  };

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'send_typing_notice') {
      typingNotices.add('${args['roomId']} ${args['typing']}');
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'pinned_messages' => jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'typing_users' => jsonEncode(
          _typingJson(args['roomId']! as String, initialTyping),
        ),
        _ => null,
      },
      bytes: null,
    );
  }
}

class _FakeTimeline implements ChatTimelineSource {
  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => const Stream.empty();

  @override
  Stream<TimelineLifecycle> get lifecycle => const Stream.empty();

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => true;

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async => true;

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  List<ChatMessage>? readMessages() => [
    ChatMessage(
      id: 'id0',
      eventId: r'$event0',
      senderId: '@bob:localhost',
      senderName: 'bob',
      body: 'hello',
      timestamp: DateTime(2026, 10, 30, 12),
    ),
  ];

  @override
  void dispose() {}
}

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
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: roomId,
            roomName: 'Room',
            threadRootEventId: threadRootEventId,
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                _FakeTimeline(),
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
