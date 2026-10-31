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

const _roomId = '!room:localhost';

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

ChatMessage _message(int index) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@bob:localhost',
  senderName: 'bob',
  body: index == _replyIndex ? 'the reply' : 'message $index',
  timestamp: DateTime(2026, 10, 30, 12, index ~/ 60, index % 60),
  replyToEventId: index == _replyIndex ? r'$event0' : null,
);

const _messageCount = 30;
const _replyIndex = _messageCount - 1;

/// The live timeline of a room with [_messageCount] messages, of which the
/// newest replies to the oldest. Each backwards pagination shows ten more.
class _FakeTimeline implements ChatTimelineSource {
  int oldestShown = _messageCount - 10;
  int loadPreviousCalls = 0;

  /// Holds [loadPrevious] back until completed.
  Future<void>? loadPreviousGate;

  final StreamController<int> _changes = StreamController.broadcast();
  final StreamController<TimelineLifecycle> _lifecycle =
      StreamController.broadcast();

  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => _changes.stream;

  @override
  Stream<TimelineLifecycle> get lifecycle => _lifecycle.stream;

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async {
    loadPreviousCalls++;
    await loadPreviousGate;
    oldestShown = (oldestShown - 10).clamp(0, _messageCount);
    _changes.add(loadPreviousCalls);
    return oldestShown == 0;
  }

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => true;

  @override
  List<ChatMessage>? readMessages() => [
    for (var i = oldestShown; i < _messageCount; i++) _message(i),
  ];

  /// Rust could not rebuild the timeline after a reconnect and started over
  /// with only the newest messages.
  void reset({required int oldestShown}) {
    this.oldestShown = oldestShown;
    _changes.add(-1);
    _lifecycle.add(const TimelineReset(_roomId));
  }

  /// Loading back the history a rebuilt timeline carries over failed
  /// ([filled] false), or it is loaded now.
  void historyGap({required bool filled, bool reachedStart = false}) =>
      _lifecycle.add(
        TimelineHistoryGap(_roomId, filled: filled, reachedStart: reachedStart),
      );

  @override
  void dispose() {}
}

void main() {
  late _FakeTimeline timeline;

  setUp(() {
    MeteorNative.instanceForTesting = _FakeNative();
    timeline = _FakeTimeline();
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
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

  Future<void> scrollToTop(WidgetTester tester) async {
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 4000));
    await tester.pumpAndSettle();
  }

  testWidgets('a reset that has not reached the start paginates again', (
    tester,
  ) async {
    await pumpPage(tester);
    await scrollToTop(tester);
    expect(timeline.oldestShown, 0);
    expect(find.text('Beginning of room'), findsOne);
    final loadsBeforeReset = timeline.loadPreviousCalls;

    timeline.reset(oldestShown: _messageCount - 5);
    await tester.pumpAndSettle();
    await scrollToTop(tester);

    expect(timeline.loadPreviousCalls, greaterThan(loadsBeforeReset));
    expect(timeline.oldestShown, 0);
    expect(find.text('message 0'), findsOne);
    expect(find.text('Message not loaded'), findsNothing);
  });

  testWidgets('the start marker waits until the start is loaded again', (
    tester,
  ) async {
    await pumpPage(tester);
    await scrollToTop(tester);
    expect(find.text('Beginning of room'), findsOne);
    final loaded = timeline.loadPreviousCalls;
    final gate = Completer<void>();
    timeline.loadPreviousGate = gate.future;

    timeline.reset(oldestShown: _messageCount - 5);
    await tester.pump();
    await tester.pump();

    expect(find.text('Beginning of room'), findsNothing);
    expect(timeline.loadPreviousCalls, greaterThan(loaded));
    gate.complete();
    await tester.pumpAndSettle();
    await scrollToTop(tester);
    expect(find.text('Beginning of room'), findsOne);
  });

  testWidgets('a gap left below the start of the room can be retried', (
    tester,
  ) async {
    await pumpPage(tester);
    await scrollToTop(tester);
    expect(find.text('Beginning of room'), findsOne);
    final loaded = timeline.loadPreviousCalls;

    timeline.historyGap(filled: false);
    await tester.pumpAndSettle();

    expect(find.text('Beginning of room'), findsNothing);
    expect(find.text('Retry'), findsOne);
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(timeline.loadPreviousCalls, loaded + 1);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Beginning of room'), findsOne);
  });

  testWidgets('a gap Rust fills on its own clears the failure', (tester) async {
    await pumpPage(tester);
    await scrollToTop(tester);
    timeline.historyGap(filled: false);
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOne);
    final loaded = timeline.loadPreviousCalls;

    timeline.historyGap(filled: true, reachedStart: true);
    await tester.pumpAndSettle();

    expect(find.text('Retry'), findsNothing);
    expect(find.text('Beginning of room'), findsOne);
    expect(timeline.loadPreviousCalls, loaded);
  });
}
