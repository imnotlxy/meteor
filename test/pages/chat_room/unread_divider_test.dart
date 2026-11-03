import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!room:localhost';

/// Answers every hub command with an empty success, except that
/// `timeline_unloaded_oldest_unread_event` names [unloadedOldestUnreadEvent].
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final List<({String name, Map<String, Object?> args})> commands = [];
  String? unloadedOldestUnreadEvent;
  final StreamController<NativeEvent> _events = StreamController.broadcast();

  @override
  Stream<NativeEvent> get events => _events.stream;

  List<Map<String, Object?>> get readPositions => [
    for (final command in commands)
      if (command.name == 'mark_room_read_up_to') command.args,
  ];

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    commands.add((name: name, args: args));
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'knock_requests' => jsonEncode({
          'roomId': _roomId,
          'requests': <Object>[],
        }),
        'pinned_messages' => jsonEncode({
          'roomId': _roomId,
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'room_identity_warnings' => jsonEncode({
          'roomId': args['roomId'],
          'warnings': <Object>[],
        }),
        'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
        'timeline_unloaded_oldest_unread_event' => jsonEncode(
          unloadedOldestUnreadEvent,
        ),
        _ => null,
      },
      bytes: null,
    );
  }
}

ChatMessage _message(int index) => ChatMessage(
  id: 'id$index',
  eventId: '\$event$index',
  senderId: '@l249_bob:localhost',
  senderName: 'bob',
  body: 'message #$index.',
  timestamp: DateTime(2026, 11, 3, 12, index ~/ 60, index % 60),
);

/// Far older than the live timeline holds.
ChatMessage _old(int index) => ChatMessage(
  id: 'old$index',
  eventId: '\$old$index',
  senderId: '@l249_bob:localhost',
  senderName: 'bob',
  body: 'old #$index.',
  timestamp: DateTime(2026, 1, 1, 12, index ~/ 60, index % 60),
);

void main() {
  late _FakeNative native;
  final l10n = lookupAppLocalizations(const Locale('en'));

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() {
    MeteorNative.instanceForTesting = null;
    clearChatRoomCaches();
  });

  Future<void> pumpRoom(
    WidgetTester tester,
    ChatTimelineFactory timelineFactory,
  ) async {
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
            key: UniqueKey(),
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: timelineFactory,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder messageText(String body) {
    final [kind, number] = body.split(' ');
    return find.textContaining('$kind #$number.', findRichText: true);
  }

  Rect listRect(WidgetTester tester) =>
      tester.getRect(find.byType(Scrollable).first);

  bool isOnScreen(WidgetTester tester, Finder finder) {
    if (finder.evaluate().isEmpty) {
      return false;
    }
    final rect = tester.getRect(finder.first);
    final list = listRect(tester);
    return rect.bottom > list.top && rect.top < list.bottom;
  }

  ScrollPosition scrollPosition(WidgetTester tester) =>
      tester.state<ScrollableState>(find.byType(Scrollable).first).position;

  ChatTimelineFactory onlyLive(ChatTimelineSource live) =>
      (roomId, {threadRootEventId, focusedEventId}) => live;

  testWidgets('a room with unread messages opens at the oldest of them under '
      'a divider', (tester) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
      readMarkerMessageId: 'id30',
    );
    await pumpRoom(tester, onlyLive(live));

    final divider = find.text(l10n.messageListNewMessages);
    expect(divider, findsOneWidget);
    final dividerRect = tester.getRect(divider);
    expect(dividerRect.top, greaterThanOrEqualTo(listRect(tester).top));
    expect(dividerRect.top, lessThan(listRect(tester).top + 60));
    expect(
      tester.getRect(messageText('message 30')).top,
      greaterThan(dividerRect.bottom),
    );
    expect(isOnScreen(tester, messageText('message 29')), isFalse);
    expect(isOnScreen(tester, messageText('message 59')), isFalse);

    // Only what is on screen was read, never the newest message.
    final reads = native.readPositions;
    expect(reads, isNotEmpty);
    expect(reads.last['reachedLatest'], isFalse);
    final readUpTo = int.parse(
      (reads.last['eventId']! as String).replaceFirst(r'$event', ''),
    );
    expect(readUpTo, greaterThanOrEqualTo(30));
    expect(readUpTo, lessThan(59));
    expect(isOnScreen(tester, messageText('message $readUpTo')), isTrue);
  });

  testWidgets('reading on moves the read position up to the newest message', (
    tester,
  ) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
      readMarkerMessageId: 'id30',
    );
    await pumpRoom(tester, onlyLive(live));
    final firstRead = native.readPositions.last['eventId']! as String;

    await tester.drag(find.byType(Scrollable).first, const Offset(0, -300));
    await tester.pumpAndSettle();

    final afterScroll = native.readPositions.last;
    expect(afterScroll['eventId'], isNot(firstRead));
    expect(afterScroll['reachedLatest'], isFalse);

    await tester.drag(find.byType(Scrollable).first, const Offset(0, -3000));
    await tester.pumpAndSettle();

    expect(native.readPositions.last, {
      'roomId': _roomId,
      'eventId': r'$event59',
      'reachedLatest': true,
    });
    // The divider stays where the unread messages started.
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(live.readMarkerMessageId, 'id30');
  });

  testWidgets('a read room opens at the newest message without a divider', (
    tester,
  ) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    await pumpRoom(tester, onlyLive(live));

    expect(find.text(l10n.messageListNewMessages), findsNothing);
    expect(isOnScreen(tester, messageText('message 59')), isTrue);
    expect(scrollPosition(tester).pixels, 0);
    expect(native.readPositions.last, {
      'roomId': _roomId,
      'eventId': r'$event59',
      'reachedLatest': true,
    });
  });

  testWidgets('the divider stays put while new messages arrive', (
    tester,
  ) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
      readMarkerMessageId: 'id30',
    );
    await pumpRoom(tester, onlyLive(live));
    final dividerTop = tester
        .getRect(find.text(l10n.messageListNewMessages))
        .top;

    // Sync moving the marker along as the user reads must not move it.
    live
      ..readMarkerMessageId = 'id40'
      ..replaceMessages([...live.messages, _message(60), _message(61)]);
    await tester.pumpAndSettle();

    // The list keeps its rows to within a sub-pixel rounding when newer
    // rows are added below.
    expect(
      tester.getRect(find.text(l10n.messageListNewMessages)).top,
      moreOrLessEquals(dividerTop, epsilon: 2),
    );
    expect(
      tester.getRect(messageText('message 30')).top,
      greaterThan(dividerTop),
    );
    expect(native.readPositions.last['reachedLatest'], isFalse);
  });

  testWidgets('a read room reopens where the user left it', (tester) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    await pumpRoom(tester, onlyLive(live));
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 1200));
    await tester.pumpAndSettle();
    final shown = [
      for (var i = 0; i < 60; i++)
        if (isOnScreen(tester, messageText('message $i'))) i,
    ];
    final newestShownTop = tester
        .getRect(messageText('message ${shown.last}'))
        .top;
    expect(shown, isNot(contains(59)));

    await tester.pumpWidget(const SizedBox());
    await pumpRoom(tester, onlyLive(live));

    expect(
      tester.getRect(messageText('message ${shown.last}')).top,
      moreOrLessEquals(newestShownTop, epsilon: 1),
    );
    expect(find.text(l10n.messageListNewMessages), findsNothing);
  });

  testWidgets('unread messages win over the position left', (tester) async {
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    await pumpRoom(tester, onlyLive(live));
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 1200));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());

    live.readMarkerMessageId = 'id40';
    await pumpRoom(tester, onlyLive(live));

    final dividerTop = tester
        .getRect(find.text(l10n.messageListNewMessages))
        .top;
    expect(dividerTop, lessThan(listRect(tester).top + 60));
    expect(isOnScreen(tester, messageText('message 40')), isTrue);
    expect(isOnScreen(tester, messageText('message 39')), isFalse);
  });

  testWidgets('unread messages older than the loaded ones open in a focused '
      'timeline', (tester) async {
    native.unloadedOldestUnreadEvent = r'$old10';
    final live = FakeTimeline(
      messages: [for (var i = 0; i < 60; i++) _message(i)],
    );
    final focused = <FakeTimeline>[];
    await pumpRoom(tester, (roomId, {threadRootEventId, focusedEventId}) {
      if (focusedEventId == null) {
        return live;
      }
      final timeline = FakeTimeline(
        messages: [for (var i = 0; i <= 40; i++) _old(i)],
        focusedEventId: focusedEventId,
        readMarkerMessageId: 'old11',
      );
      focused.add(timeline);
      return timeline;
    });

    expect(focused.single.focusedEventId, r'$old10');
    final divider = find.text(l10n.messageListNewMessages);
    expect(divider, findsOneWidget);
    expect(tester.getRect(divider).top, lessThan(listRect(tester).top + 60));
    expect(isOnScreen(tester, messageText('old 11')), isTrue);
    expect(isOnScreen(tester, messageText('message 59')), isFalse);
    expect(native.readPositions, isNotEmpty);
    expect(native.readPositions.last['reachedLatest'], isFalse);
    expect(
      native.readPositions.every(
        (read) => (read['eventId']! as String).startsWith(r'$old'),
      ),
      isTrue,
    );
  });
}
