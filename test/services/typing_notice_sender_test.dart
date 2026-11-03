import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/typing_notice_sender.dart';

void main() {
  late List<bool> sent;
  late TypingNoticeSender sender;

  setUp(() {
    TypingNoticeSender.forgetQueuedNotices();
    sent = [];
    sender = TypingNoticeSender(
      '!room:localhost',
      send: (roomId, {required typing}) async => sent.add(typing),
    );
  });

  // `testWidgets` runs on fake time, so the timers can be stepped through.
  testWidgets('sends one notice and renews it while typing goes on', (
    tester,
  ) async {
    sender.composerChanged('h');
    sender.composerChanged('he');
    expect(sent, [true]);

    await tester.pump(const Duration(seconds: 2));
    sender.composerChanged('hel');
    await tester.pump(const Duration(seconds: 2));
    sender.composerChanged('hell');
    expect(sent, [true, true]);

    sender.stop();
  });

  testWidgets('sends nothing while typing notifications are off', (
    tester,
  ) async {
    sender.isEnabled = false;
    sender.composerChanged('hi');
    await tester.pump(const Duration(seconds: 10));
    sender.stop();
    await tester.pump();
    expect(sent, isEmpty);

    sender.isEnabled = true;
    sender.composerChanged('hi again');
    await tester.pump();
    expect(sent, [true]);
    sender.stop();
    await tester.pump();
  });

  testWidgets('turning typing notifications off withdraws the notice once', (
    tester,
  ) async {
    sender.composerChanged('hi');
    await tester.pump();
    sender.isEnabled = false;
    await tester.pump();
    expect(sent, [true, false]);

    sender.composerChanged('hi there');
    await tester.pump(const Duration(seconds: 10));
    expect(sent, [true, false]);
  });

  testWidgets('withdraws the notice after a pause', (tester) async {
    sender.composerChanged('hi');
    await tester.pump(const Duration(seconds: 4));
    expect(sent, [true]);
    await tester.pump(const Duration(seconds: 1));
    expect(sent, [true, false]);

    await tester.pump(const Duration(seconds: 10));
    expect(sent, [true, false]);
  });

  testWidgets('withdraws the notice when the composer is emptied or sent', (
    tester,
  ) async {
    sender.composerChanged('hi');
    sender.composerChanged('  ');
    await tester.pump();
    expect(sent, [true, false]);

    sender.composerChanged('again');
    await tester.pump();
    sender.stop();
    sender.stop();
    await tester.pump();
    expect(sent, [true, false, true, false]);
  });

  testWidgets('ignores changes that keep the text', (tester) async {
    sender.composerChanged('hi');
    sender.stop();
    sender.composerChanged('hi');
    await tester.pump();
    expect(sent, [true, false]);
  });

  testWidgets('a restored draft does not count as typing', (tester) async {
    sender.reset('draft');
    sender.composerChanged('draft');
    expect(sent, isEmpty);

    sender.composerChanged('draft!');
    expect(sent, [true]);
    sender.stop();
  });

  testWidgets('a failed notice is neither retried nor thrown', (tester) async {
    final attempts = <bool>[];
    final failing = TypingNoticeSender(
      '!room:localhost',
      send: (roomId, {required typing}) async {
        attempts.add(typing);
        throw StateError('offline');
      },
    );
    failing.composerChanged('hi');
    await tester.pump(const Duration(seconds: 3));
    failing.composerChanged('hi!');
    await tester.pump(const Duration(seconds: 1));
    expect(attempts, [true]);
    failing.stop();
    await tester.pump();
    expect(attempts, [true, false]);
  });

  group('with notices in flight', () {
    late List<String> calls;
    late List<Completer<void>> pending;

    Future<void> slowSend(String roomId, {required bool typing}) {
      calls.add('$roomId $typing');
      final completer = Completer<void>();
      pending.add(completer);
      return completer.future;
    }

    setUp(() {
      calls = [];
      pending = [];
    });

    testWidgets('withdrawing waits until the notice in flight settles', (
      tester,
    ) async {
      final slow = TypingNoticeSender('!room:localhost', send: slowSend);
      slow.composerChanged('hi');
      slow.stop();
      await tester.pump();
      expect(calls, ['!room:localhost true']);

      pending.single.completeError(StateError('rate limited'));
      await tester.pump();
      expect(calls, ['!room:localhost true', '!room:localhost false']);
      pending.last.complete();
    });

    testWidgets('a notice withdrawn before its turn is never sent', (
      tester,
    ) async {
      final slow = TypingNoticeSender('!room:localhost', send: slowSend);
      slow.composerChanged('hi');
      slow.composerChanged('');
      slow.composerChanged('hi again');
      slow.stop();
      for (var settled = 0; settled < 3; settled++) {
        await tester.pump();
        if (settled < pending.length) {
          pending[settled].complete();
        }
      }
      await tester.pump();
      expect(calls, [
        '!room:localhost true',
        '!room:localhost false',
        '!room:localhost false',
      ]);
    });

    testWidgets('senders of the same room take turns', (tester) async {
      final left = TypingNoticeSender('!room:localhost', send: slowSend);
      left.composerChanged('hi');
      left.stop();
      final reopened = TypingNoticeSender('!room:localhost', send: slowSend);
      reopened.composerChanged('back');
      final other = TypingNoticeSender('!other:localhost', send: slowSend);
      other.composerChanged('elsewhere');
      await tester.pump();
      expect(calls, ['!room:localhost true', '!other:localhost true']);

      pending.first.complete();
      await tester.pump();
      pending.last.complete();
      await tester.pump();
      expect(calls, [
        '!room:localhost true',
        '!other:localhost true',
        '!room:localhost false',
        '!room:localhost true',
      ]);

      for (final completer in pending.where((c) => !c.isCompleted)) {
        completer.complete();
      }
      reopened.stop();
      other.stop();
      await tester.pump();
    });
  });
}
