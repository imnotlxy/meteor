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
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

const _roomId = '!room:localhost';
const _replyEventId = r'$reply';

/// Answers every hub command with an empty success, so the page can run
/// without the Rust library.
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
          'roomId': _roomId,
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
        _ => null,
      },
      bytes: null,
    );
  }
}

final _ancientMessage = ThreadEventPreview(
  eventId: r'$ancient',
  senderId: '@carol:localhost',
  senderName: 'carol',
  preview: const MessagePreview.text('said long ago'),
  timestamp: DateTime(2020),
);

/// A room whose start is loaded and whose only message replies to a message
/// that isn't, as if it were thousands of messages back.
class _FakeTimeline implements ChatTimelineSource {
  _FakeTimeline(this.details);

  ChatReplyDetails details;
  final List<String> fetchedReplies = [];
  int loadPreviousCalls = 0;

  /// Makes [fetchReplyDetails] fail, as when the timeline is gone.
  bool failFetching = false;

  /// What the SDK reports once [fetchReplyDetails] was called.
  ChatReplyDetails? fetchedDetails;
  final StreamController<int> _changes = StreamController.broadcast();
  int _revision = 0;

  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => _changes.stream;

  final StreamController<TimelineLifecycle> _lifecycle =
      StreamController.broadcast();

  /// What [fetchReplyDetails] says about whether the timeline holds the
  /// reply.
  bool holdsReply = true;

  /// Holds [fetchReplyDetails] back until completed.
  Future<void>? fetchGate;

  @override
  Stream<TimelineLifecycle> get lifecycle => _lifecycle.stream;

  /// Another instance took over, e.g. one rebuilt after a reconnect.
  void replace() => _lifecycle.add(const TimelineReplaced(_roomId));

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async {
    loadPreviousCalls++;
    return true;
  }

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async {
    fetchedReplies.add(replyEventId);
    final fails = failFetching;
    await fetchGate;
    if (fails) {
      throw StateError('no timeline');
    }
    final fetched = fetchedDetails;
    if (fetched != null) {
      update(fetched);
    }
    return holdsReply;
  }

  void update(ChatReplyDetails details) {
    this.details = details;
    _changes.add(++_revision);
  }

  @override
  List<ChatMessage>? readMessages() => [
    ChatMessage(
      id: 'reply-$_revision',
      eventId: _replyEventId,
      senderId: '@bob:localhost',
      senderName: 'bob',
      body: 'the reply',
      timestamp: DateTime(2026, 10, 31),
      replyToEventId: r'$ancient',
      replyDetails: details,
    ),
  ];

  @override
  void dispose() {}
}

void main() {
  setUp(() => MeteorNative.instanceForTesting = _FakeNative());

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester, _FakeTimeline timeline) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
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
  }

  testWidgets('a reply to an unloaded message fetches and quotes only it', (
    tester,
  ) async {
    final timeline =
        _FakeTimeline(const ChatReplyDetails(ChatReplyStatus.unavailable))
          ..fetchedDetails = ChatReplyDetails(
            ChatReplyStatus.ready,
            preview: _ancientMessage,
          );

    await pumpPage(tester, timeline);

    expect(timeline.fetchedReplies, [_replyEventId]);
    expect(find.text('carol'), findsOne);
    expect(find.text('said long ago'), findsOne);
    expect(find.text('Message not loaded'), findsNothing);
  });

  testWidgets('a quote being fetched is not requested again', (tester) async {
    final timeline = _FakeTimeline(
      const ChatReplyDetails(ChatReplyStatus.unavailable),
    )..fetchedDetails = const ChatReplyDetails(ChatReplyStatus.pending);

    await pumpPage(tester, timeline);
    timeline.update(const ChatReplyDetails(ChatReplyStatus.pending));
    await tester.pumpAndSettle();

    expect(timeline.fetchedReplies, [_replyEventId]);
    expect(find.text('Loading message…'), findsOne);
  });

  testWidgets('a quote that cannot be fetched says so without retrying', (
    tester,
  ) async {
    final timeline = _FakeTimeline(
      const ChatReplyDetails(ChatReplyStatus.unavailable),
    )..fetchedDetails = const ChatReplyDetails(ChatReplyStatus.error);

    await pumpPage(tester, timeline);
    timeline.update(const ChatReplyDetails(ChatReplyStatus.error));
    await tester.pumpAndSettle();

    expect(timeline.fetchedReplies, [_replyEventId]);
    expect(find.text('Message unavailable'), findsOne);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a quote whose request fails says so without retrying', (
    tester,
  ) async {
    final timeline = _FakeTimeline(
      const ChatReplyDetails(ChatReplyStatus.unavailable),
    )..failFetching = true;

    await pumpPage(tester, timeline);
    timeline.update(const ChatReplyDetails(ChatReplyStatus.unavailable));
    await tester.pumpAndSettle();

    expect(timeline.fetchedReplies, [_replyEventId]);
    expect(find.text('Message unavailable'), findsOne);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a quote the timeline already has is not fetched', (
    tester,
  ) async {
    final timeline = _FakeTimeline(
      ChatReplyDetails(ChatReplyStatus.ready, preview: _ancientMessage),
    );

    await pumpPage(tester, timeline);

    expect(timeline.fetchedReplies, isEmpty);
    expect(find.text('said long ago'), findsOne);
  });

  testWidgets('a rebuilt timeline without the quote fetches it again', (
    tester,
  ) async {
    final timeline = _FakeTimeline(
      ChatReplyDetails(ChatReplyStatus.ready, preview: _ancientMessage),
    );
    await pumpPage(tester, timeline);

    timeline.update(const ChatReplyDetails(ChatReplyStatus.unavailable));
    await tester.pumpAndSettle();

    expect(timeline.fetchedReplies, [_replyEventId]);
  });

  testWidgets('a reply carried over a rebuild is fetched once it is held', (
    tester,
  ) async {
    final timeline = _FakeTimeline(
      const ChatReplyDetails(ChatReplyStatus.awaitingTimeline),
    );
    await pumpPage(tester, timeline);

    expect(timeline.fetchedReplies, isEmpty);
    expect(find.text('Loading message…'), findsOne);

    timeline.update(const ChatReplyDetails(ChatReplyStatus.unavailable));
    await tester.pumpAndSettle();

    expect(timeline.fetchedReplies, [_replyEventId]);
  });

  testWidgets('a reply the timeline does not hold is not given up on', (
    tester,
  ) async {
    final timeline = _FakeTimeline(
      const ChatReplyDetails(ChatReplyStatus.unavailable),
    )..holdsReply = false;
    await pumpPage(tester, timeline);
    timeline.update(const ChatReplyDetails(ChatReplyStatus.unavailable));
    await tester.pumpAndSettle();

    expect(timeline.fetchedReplies, [_replyEventId]);
    expect(find.text('Message unavailable'), findsNothing);

    timeline
      ..holdsReply = true
      ..replace();
    await tester.pumpAndSettle();

    expect(timeline.fetchedReplies, [_replyEventId, _replyEventId]);
  });

  testWidgets('a failure of a replaced timeline is not held against the next', (
    tester,
  ) async {
    final gate = Completer<void>();
    final timeline =
        _FakeTimeline(const ChatReplyDetails(ChatReplyStatus.unavailable))
          ..failFetching = true
          ..fetchGate = gate.future;
    await pumpPage(tester, timeline);
    expect(timeline.fetchedReplies, [_replyEventId]);

    timeline
      ..failFetching = false
      ..fetchedDetails = ChatReplyDetails(
        ChatReplyStatus.ready,
        preview: _ancientMessage,
      )
      ..replace();
    await tester.pumpAndSettle();
    gate.complete();
    await tester.pumpAndSettle();

    expect(timeline.fetchedReplies, [_replyEventId, _replyEventId]);
    expect(find.text('Message unavailable'), findsNothing);
    expect(find.text('said long ago'), findsOne);
  });
}
