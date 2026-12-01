import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/pages/chat_room/pinned/pinned_messages_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';

const _roomId = '!room:localhost';

Map<String, Object?> _pinned(String roomId, List<String> eventIds) => {
  'roomId': roomId,
  'canPin': true,
  'isLoading': false,
  'messages': [
    for (final eventId in eventIds)
      {'eventId': eventId, 'message': null, 'isRedacted': false},
  ],
};

void main() {
  late FakeNative native;
  late PinnedMessagesModel model;
  late List<(PinnedMessagesReport, HubException?)> reports;

  List<String> shown() => [
    for (final pinned in model.pinned.messages) pinned.eventId,
  ];

  setUp(() {
    native = FakeNative(failUnanswered: true);
    MeteorNative.instanceForTesting = native;
    reports = [];
    model = PinnedMessagesModel(
      const AccountHub(null),
      const AccountEvents(null),
      roomId: _roomId,
      initial: PinnedMessages.fromJson(_pinned(_roomId, [r'$a', r'$b'])),
    )..onReport = (report, error) => reports.add((report, error));
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('shows what the page was opened with', () {
    expect(shown(), [r'$a', r'$b']);
  });

  test('follows what Rust reports of its room, and of no other', () async {
    native.emit('pinned_messages', _pinned('!other:localhost', [r'$x']));
    await pumpEventQueue();
    expect(shown(), [r'$a', r'$b']);

    native.emit('pinned_messages', _pinned(_roomId, [r'$b']));
    await pumpEventQueue();
    expect(shown(), [r'$b']);
  });

  test('unpins a message once however often asked, and leaves it until '
      'Rust reports it gone', () async {
    native.responses['unpin_message'] = null;
    final answer = native.gates['unpin_message'] = Completer<void>();

    final unpinning = model.unpin(r'$a');
    await model.unpin(r'$a');
    expect(model.unpinning.contains(r'$a'), isTrue);
    expect(model.unpinning.contains(r'$b'), isFalse);
    answer.complete();
    await unpinning;

    expect(native.argsOf('unpin_message'), [
      {'roomId': _roomId, 'eventId': r'$a'},
    ]);
    expect(model.unpinning.isEmpty, isTrue);
    expect(shown(), [r'$a', r'$b']);
    expect(reports, isEmpty);
  });

  test('an unpinning that failed is reported', () async {
    native.responses['unpin_message'] = commandFailure('no', 'forbidden');

    await model.unpin(r'$a');

    expect(reports.single.$1, PinnedMessagesReport.unpinFailed);
    expect(reports.single.$2?.code, HubErrorCode.forbidden);
    expect(model.unpinning.isEmpty, isTrue);
  });

  test('once the page is gone a failure reaches nobody', () async {
    final answer = native.gates['unpin_message'] = Completer<void>();
    final unpinning = model.unpin(r'$a');
    model.dispose();

    answer.complete();
    await unpinning;

    expect(reports, isEmpty);
    model = PinnedMessagesModel(
      const AccountHub(null),
      const AccountEvents(null),
      roomId: _roomId,
      initial: PinnedMessages.fromJson(_pinned(_roomId, const [])),
    );
  });
}
