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

const _roomId = '!deleted:localhost';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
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

class _FakeTimeline implements ChatTimelineSource {
  _FakeTimeline(this.messages);

  List<ChatMessage> messages;
  int reads = 0;
  final StreamController<int> _changes = StreamController.broadcast();

  void replaceMessages(List<ChatMessage> next) {
    messages = next;
    _changes.add(next.length);
  }

  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => _changes.stream;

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
  List<ChatMessage>? readMessages() {
    reads++;
    return messages;
  }

  @override
  void dispose() {}
}

final _messages = [
  ChatMessage(
    id: 'kept',
    eventId: r'$kept',
    senderId: '@bob:localhost',
    senderName: 'Bob',
    body: 'Still here',
    timestamp: DateTime(2026, 1, 1, 10),
  ),
  ChatMessage(
    id: 'moderated',
    eventId: r'$moderated',
    isSystem: true,
    senderId: '@bob:localhost',
    senderName: 'Bob',
    body: '',
    redaction: const ChatRedaction(
      redactedById: '@carol:localhost',
      redactedByName: 'Carol',
      reason: 'Spam',
    ),
    timestamp: DateTime(2026, 1, 1, 10, 1),
  ),
  ChatMessage(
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
    MeteorNative.instanceForTesting = _FakeNative();
    dataDir = await Directory.systemTemp.createTemp('meteor_deleted_test');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  testWidgets('the setting hides and shows deleted messages right away', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = _FakeTimeline(_messages);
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
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    await tester.runAsync(() => settings.setShowDeletedMessages(false));
    final timeline = _FakeTimeline([_messages[0], _messages[2]]);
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
