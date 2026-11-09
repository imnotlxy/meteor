import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_system.dart';
import 'package:meteor/services/call/ring_watch.dart';

import '../../pages/call/call_fakes.dart';

void main() {
  late CallHarness harness;

  setUp(() => harness = CallHarness());

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  group('the end Telecom is told', () {
    test('of a call this device was in', () {
      expect(telecomEndOf(CallEnd.othersLeft), TelecomEnd.remote);
      expect(telecomEndOf(CallEnd.declined), TelecomEnd.remote);
      expect(telecomEndOf(CallEnd.slotClosed), TelecomEnd.remote);
      expect(telecomEndOf(CallEnd.unanswered), TelecomEnd.canceled);
      expect(telecomEndOf(CallEnd.removedElsewhere), TelecomEnd.other);
    });

    test('of a ring that stopped before it was answered here', () {
      expect(telecomEndOfRing(RingEnd.declined), TelecomEnd.rejected);
      expect(telecomEndOfRing(RingEnd.answered), TelecomEnd.answeredElsewhere);
      expect(telecomEndOfRing(RingEnd.callerLeft), TelecomEnd.missed);
      expect(telecomEndOfRing(RingEnd.rangOut), TelecomEnd.missed);
      expect(telecomEndOfRing(RingEnd.untold), TelecomEnd.missed);
    });

    test('Rust codes the reasons in their order, and the rest as untold', () {
      expect([0, 1, 2, 3, -1, 4].map(RingEnd.fromCode), [
        RingEnd.declined,
        RingEnd.answered,
        RingEnd.callerLeft,
        RingEnd.rangOut,
        RingEnd.untold,
        RingEnd.untold,
      ]);
    });
  });

  test('a call goes to the system before its media starts', () async {
    await harness.center.call(dm);
    expect(harness.system.log, ['dial $dm Bob']);
    expect(harness.log, [
      'ask microphone',
      'start $dm',
      'join $dm audio mic=true camera=false',
    ]);
    expect(harness.center.active!.systemAudio, isTrue);
  });

  test('without the system the call keeps its audio to itself', () async {
    harness.system.takesAudio = false;
    await harness.center.call(dm);
    expect(harness.center.active!.systemAudio, isFalse);
  });

  test(
    'the call is active once someone answers, and ends as they leave',
    () async {
      harness.center.screenShown = true;
      await harness.center.call(dm);
      final media = harness.media.single;
      media.tell(mediaState(session: callSession(own: OwnCallState.joined)));
      expect(harness.system.log, ['dial $dm Bob']);
      media.tell(
        mediaState(
          session: callSession(own: OwnCallState.joined, others: [bob]),
        ),
      );
      media.tell(mediaState(session: callSession(own: OwnCallState.joined)));
      await settle();
      expect(harness.system.log, [
        'dial $dm Bob',
        'activate $dm',
        'end $dm remote',
      ]);
    },
  );

  test('a ring nobody answered is canceled', () async {
    harness.center.screenShown = true;
    await harness.center.call(dm);
    harness.media.single.tell(
      mediaState(
        session: callSession(
          own: OwnCallState.joined,
          ring: OutgoingRingState.unanswered,
        ),
      ),
    );
    await settle();
    expect(harness.system.log.last, 'end $dm canceled');
  });

  test('hanging up here ends the call as local, once', () async {
    await harness.center.call(dm);
    await harness.center.hangUp();
    await harness.center.hangUp();
    expect(harness.system.log, ['dial $dm Bob', 'end $dm local']);
  });

  test('answering here answers the ring the system has', () async {
    await harness.center.answer(incoming());
    expect(harness.system.log, ['answer $dm \$ring']);
  });

  test('a ring rings in the system until Rust tells why it stopped', () async {
    await harness.center.start();
    harness.directory.ring([
      incoming(),
      incoming(
        roomId: '!group:x',
        eventId: r'$group',
        kind: IncomingCallKind.notification,
      ),
    ]);
    await settle();
    harness.directory.ring([incoming()]);
    await settle();
    expect(harness.system.log, ['ring $dm \$ring Bob']);
    expect(harness.ringWatches.keys, [r'$ring']);

    harness.ringWatches[r'$ring']!.complete(RingEnd.answered);
    await settle();
    expect(
      harness.system.log.last,
      'ring stopped $dm \$ring answeredElsewhere',
    );
  });

  test('a ring in a group room names the caller', () async {
    harness.directory.rooms['!group:x'] = const CallRoomInfo(
      name: 'Team',
      isDirect: false,
    );
    await harness.center.start();
    harness.directory.ring([incoming(roomId: '!group:x')]);
    await settle();
    expect(harness.system.log, ['ring !group:x \$ring Bob']);
  });

  test(
    'a ring whose watch could not tell why it stopped is let go of',
    () async {
      await harness.center.start();
      harness.directory.ring([incoming()]);
      await settle();
      harness.ringWatches[r'$ring']!.complete(RingEnd.untold);
      await settle();
      expect(harness.system.log, ['ring $dm \$ring Bob', 'release $dm \$ring']);
    },
  );

  test('the ring of this account carries it to the system', () async {
    await harness.center.start();
    harness.directory.ring([incoming()]);
    await settle();
    expect(harness.system.rang.single.accountId, me);
  });

  test('ending the call center lets go of the rings it holds', () async {
    await harness.center.start();
    harness.directory.ring([incoming()]);
    await settle();
    harness.center.dispose();
    await settle();
    await settle();
    expect(harness.system.log, ['ring $dm \$ring Bob', 'release $dm \$ring']);
  });

  test(
    'a ring that stopped while the system was still told of it ends after',
    () async {
      await harness.center.start();
      final ringing = Completer<void>();
      harness.system.ringing = ringing.future;
      harness.directory.ring([incoming()]);
      await settle();
      harness.ringWatches[r'$ring']!.complete(RingEnd.callerLeft);
      harness.center.dispose();
      await settle();
      ringing.complete();
      await settle();
      await settle();
      expect(harness.system.log, [
        'ring $dm \$ring Bob',
        'ring stopped $dm \$ring missed',
      ]);
    },
  );

  test(
    'a decline of a ring the ended call center still holds reaches Rust',
    () async {
      await harness.center.start();
      harness.directory.ring([incoming()]);
      await settle();
      harness.center.dispose();
      harness.system.actionController.add(
        TelecomDecline(
          const TelecomCall(
            roomId: dm,
            accountId: me,
            name: 'Bob',
            eventId: r'$ring',
          ),
        ),
      );
      await settle();
      await settle();
      expect(harness.log, ['decline $dm \$ring']);
    },
  );

  group('the user, through the system,', () {
    Future<void> act(TelecomAction action) async {
      harness.system.actionController.add(action);
      await settle();
      await settle();
    }

    test('hangs up the call this device is in', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await act(const TelecomHangUp(me, '!other:x'));
      await act(const TelecomHangUp('@other:x', dm));
      expect(harness.center.active, isNotNull);
      await act(const TelecomHangUp(me, dm));
      expect(harness.center.active, isNull);
      expect(harness.system.log.last, 'end $dm local');
    });

    test('mutes and unmutes', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await act(const TelecomMute(me, dm, muted: true));
      expect(harness.log.last, 'microphone false');
      await act(const TelecomMute(me, dm, muted: false));
      expect(harness.log.last, 'microphone true');
    });

    test('declines a ring of this account', () async {
      await harness.center.start();
      await act(
        TelecomDecline(
          const TelecomCall(
            roomId: dm,
            accountId: '@other:x',
            name: 'Bob',
            eventId: r'$ring',
          ),
        ),
      );
      expect(harness.log, isEmpty);
      await act(
        TelecomDecline(
          const TelecomCall(
            roomId: dm,
            accountId: me,
            name: 'Bob',
            eventId: r'$ring',
          ),
        ),
      );
      expect(harness.log, ['decline $dm \$ring']);
    });

    test('learns where the audio may play', () async {
      await harness.center.start();
      await harness.center.call(dm);
      const speaker = TelecomRoute(
        id: 's',
        name: 'Speaker',
        kind: TelecomRouteKind.speaker,
      );
      await act(
        const TelecomRoutes(
          me,
          dm,
          routes: [
            TelecomRoute(
              id: 'e',
              name: 'Earpiece',
              kind: TelecomRouteKind.earpiece,
            ),
            speaker,
          ],
          current: 'e',
        ),
      );
      expect(harness.center.active!.routes, hasLength(2));
      expect(harness.center.active!.currentRoute, 'e');
      await harness.center.setRoute(speaker);
      expect(harness.system.log.last, 'route $dm s');
    });

    test(
      'answers from the notification, and the call screen comes up',
      () async {
        harness.system.pending = TelecomCall(
          roomId: dm,
          accountId: me,
          name: 'Bob',
          eventId: r'$ring',
          callerId: bob,
          expiresAt: DateTime(2030),
        );
        final screens = <void>[];
        harness.center.screenRequests.listen(screens.add);
        await harness.center.start();
        await settle();
        expect(harness.system.log, ['answer $dm \$ring']);
        expect(harness.center.active?.direction, CallDirection.incoming);
        expect(screens, hasLength(1));
      },
    );

    test('leaves an answer for another account to that account', () async {
      harness.system.pending = const TelecomCall(
        roomId: dm,
        accountId: '@other:x',
        name: 'Bob',
        eventId: r'$ring',
      );
      await harness.center.start();
      await act(TelecomAnswerPending(harness.system.pending!));
      expect(harness.center.active, isNull);
      expect(harness.system.log, isEmpty);
    });
  });

  test('the camera going on makes the call a video call', () async {
    await harness.center.call(dm);
    final media = harness.media.single;
    media.tell(
      mediaState(
        session: callSession(own: OwnCallState.joined),
        cameraWanted: true,
      ),
    );
    expect(harness.system.log.last, 'video $dm true');
  });
}
