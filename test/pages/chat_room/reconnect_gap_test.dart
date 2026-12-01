import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

const _roomId = '!room:localhost';

/// Loaded before the reconnect; the newest messages follow from 1000 on.
const _shownBefore = 200;
const _missed = 100;

final _messages = <int, ChatMessage>{};

Finder _body(int index) => find.textContaining(RegExp('message $index(?!\\d)'));

/// Decoded once, as `NativeTimeline` keeps unchanged messages identical.
ChatMessage _message(int index) => _messages.putIfAbsent(
  index,
  () => chatMessage(
    id: 'id$index',
    eventId: '\$event$index',
    body: 'message $index',
    timestamp: DateTime(2026, 10, 31, 12, index ~/ 60, index % 60),
  ),
);

class _FakeTimeline extends FakeTimeline {
  _FakeTimeline()
    : super(messages: [for (var i = 0; i < _shownBefore; i++) _message(i)]);

  void show(List<int> shown) =>
      replaceMessages([for (final i in shown) _message(i)]);
}

void main() {
  late _FakeTimeline timeline;

  setUp(() {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    timeline = _FakeTimeline();
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    await pumpChatRoom(
      tester,
      viewSize: const Size(600, 900),
      roomId: _roomId,
      timeline: timeline,
    );
    await tester.pumpAndSettle();
  }

  testWidgets('filling the gap below the viewport keeps the read position', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.scrollUntilVisible(
      _body(80),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    final read = _body(
      List.generate(_shownBefore, (i) => i).firstWhere((i) {
        final body = _body(i);
        if (body.evaluate().isEmpty) return false;
        final top = tester.getTopLeft(body).dy;
        return top > 200 && top < 600;
      }),
    );
    final readAt = tester.getTopLeft(read).dy;

    const newest = [1000, 1001, 1002];
    timeline.show([for (var i = 0; i < _shownBefore; i++) i, ...newest]);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(read).dy, closeTo(readAt, 4));

    timeline.show([
      for (var i = 0; i < _shownBefore + _missed; i++) i,
      ...newest,
    ]);
    await tester.pumpAndSettle();

    expect(tester.getTopLeft(read).dy, closeTo(readAt, 4));
  });
}
