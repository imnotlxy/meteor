import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!room:localhost';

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

class _FakeTimeline extends FakeTimeline {
  int oldestShown = _messageCount - 10;

  @override
  Future<bool> loadPrevious(int limit) async {
    loadPreviousCalls++;
    oldestShown = (oldestShown - 10).clamp(0, _messageCount);
    notifyChanged();
    return oldestShown == 0;
  }

  @override
  List<ChatMessage>? readMessages() => [
    for (var i = oldestShown; i < _messageCount; i++) _message(i),
  ];

  /// Loading back the history a rebuilt timeline carries over failed
  /// ([filled] false), or it is loaded now.
  void historyGap({required bool filled, bool reachedStart = false}) =>
      emitLifecycle(
        TimelineHistoryGap(_roomId, filled: filled, reachedStart: reachedStart),
      );
}

void main() {
  late _FakeTimeline timeline;

  setUp(() {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    timeline = _FakeTimeline();
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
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
