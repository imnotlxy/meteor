import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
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

  test(
    'a ring answered here stops only once the system heard of the answer',
    () async {
      await harness.center.start();
      harness.directory.ring([incoming()]);
      await settle();
      final told = Completer<void>();
      harness.system.answering = told.future;
      final answering = harness.center.answer(incoming());
      await settle();
      harness.ringWatches[r'$ring']!.complete(RingEnd.answered);
      await settle();
      await settle();
      expect(harness.system.log, ['ring $dm \$ring Bob', 'answer $dm \$ring']);

      told.complete();
      await answering;
      await settle();
      expect(harness.system.log, [
        'ring $dm \$ring Bob',
        'answer $dm \$ring',
        'ring stopped $dm \$ring answeredElsewhere',
      ]);
    },
  );

  test('a ring answered here stops when the answer got nowhere', () async {
    await harness.center.start();
    harness.directory.ring([incoming()]);
    await settle();
    final told = Completer<void>();
    harness.system.answering = told.future;
    final answering = harness.center.answer(incoming());
    await settle();
    harness.ringWatches[r'$ring']!.complete(RingEnd.answered);
    await harness.center.hangUp();
    told.complete();
    await answering;
    await settle();
    expect(harness.system.log, [
      'ring $dm \$ring Bob',
      'answer $dm \$ring',
      'end $dm local',
      'ring stopped $dm \$ring answeredElsewhere',
    ]);
  });

  group('answering while the microphone is not allowed yet', () {
    late Completer<void> dialog;

    setUp(() async {
      await harness.center.start();
      harness.directory.ring([incoming()]);
      await settle();
      dialog = Completer<void>();
      harness.microphone.dialog = dialog;
    });

    test('stops the ring while the user is asked', () async {
      final answering = harness.center.answer(incoming());
      await settle();
      expect(harness.log, contains('ask microphone'));
      expect(harness.system.log, ['ring $dm \$ring Bob', 'answer $dm \$ring']);
      harness.ringWatches[r'$ring']!.complete(RingEnd.answered);
      await settle();
      expect(
        harness.system.log.last,
        'ring stopped $dm \$ring answeredElsewhere',
      );
      dialog.complete();
      await answering;
    });

    test('goes on without the microphone once refused', () async {
      harness.microphone.allowed = false;
      final answering = harness.center.answer(incoming());
      await settle();
      dialog.complete();
      await answering;
      expect(harness.system.log, ['ring $dm \$ring Bob', 'answer $dm \$ring']);
      expect(harness.center.active!.microphoneDenied, isTrue);
      expect(harness.center.active!.systemAudio, isTrue);
      expect(harness.log.last, 'join $dm audio mic=false camera=false');
    });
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

  test('an answer from a notification of another account brings that '
      'account in front only while calls are on', () {
    final answer = TelecomAnswerPending(
      const TelecomCall(roomId: dm, accountId: 'other', name: 'Bob'),
    );
    expect(accountToAnswerIn(answer, callsEnabled: true, inFront: me), 'other');
    expect(accountToAnswerIn(answer, callsEnabled: false, inFront: me), isNull);
    expect(
      accountToAnswerIn(answer, callsEnabled: true, inFront: 'other'),
      isNull,
    );
  });

  group('turning calls off', () {
    Future<void> settled() async {
      for (var i = 0; i < 5; i++) {
        await settle();
      }
    }

    test('ends a ring the push holds as well', () async {
      await harness.center.start();
      harness.system.holdElsewhere(r'$ring');
      harness.directory.ring([incoming()]);
      await settle();
      expect(harness.system.holds[r'$ring'], hasLength(2));

      harness.center.enabled = false;
      await settled();
      expect(harness.system.holds, isEmpty);
      expect(harness.system.log, [
        'ring $dm \$ring Bob',
        'ring stopped $dm \$ring missed',
      ]);
    });

    test('and on again rings in the system once more', () async {
      await harness.center.start();
      harness.directory.ring([incoming()]);
      await settle();

      harness.center
        ..enabled = false
        ..enabled = true;
      await settled();
      expect(harness.system.holds[r'$ring'], hasLength(1));
      expect(harness.system.log, [
        'ring $dm \$ring Bob',
        'ring stopped $dm \$ring missed',
        'ring $dm \$ring Bob',
      ]);

      harness.center.enabled = false;
      await settled();
      expect(harness.system.holds, isEmpty);
    });

    test('and on again while the system is told of the ring rings it once '
        'more', () async {
      await harness.center.start();
      final ringing = Completer<void>();
      harness.system.ringing = ringing.future;
      harness.directory.ring([incoming()]);
      await settle();
      harness.system.ringing = null;

      harness.center
        ..enabled = false
        ..enabled = true;
      await settled();
      ringing.complete();
      await settled();
      expect(harness.system.holds[r'$ring'], hasLength(1));
    });

    test('while the caller is looked up rings nothing in the system', () async {
      await harness.center.start();
      final lookup = Completer<void>();
      harness.directory.roomLookup = lookup.future;
      harness.directory.ring([incoming()]);
      await settle();

      harness.center.enabled = false;
      lookup.complete();
      await settled();
      expect(harness.system.log, isEmpty);
    });

    test('while the system is told of the ring ends it after', () async {
      await harness.center.start();
      final ringing = Completer<void>();
      harness.system.ringing = ringing.future;
      harness.directory.ring([incoming()]);
      await settle();

      harness.center.enabled = false;
      ringing.complete();
      await settled();
      expect(harness.system.holds, isEmpty);
      expect(harness.system.log, [
        'ring $dm \$ring Bob',
        'ring stopped $dm \$ring missed',
      ]);
    });
  });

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
        harness.directory.incoming = [incoming()];
        final screens = <void>[];
        harness.center.screenRequests.listen(screens.add);
        await harness.center.start();
        await settle();
        expect(harness.system.log, [
          'ring $dm \$ring Bob',
          'answer $dm \$ring',
        ]);
        expect(harness.center.active?.direction, CallDirection.incoming);
        expect(screens, hasLength(1));
      },
    );

    group('an answer whose ring has not come', () {
      const pending = TelecomCall(
        roomId: dm,
        accountId: me,
        name: 'Bob',
        eventId: r'$ring',
      );
      const group = '!group:x';
      late List<void> screens;

      Future<void> awaitRing() async {
        harness.system.pending = pending;
        screens = [];
        harness.center.screenRequests.listen(screens.add);
        await harness.center.start();
        await settle();
      }

      bool answered(String roomId) =>
          harness.log.any((line) => line.startsWith('answer $roomId')) ||
          harness.system.log.any((line) => line.startsWith('answer $roomId'));

      test('shows the call connecting, and answers nothing', () async {
        await awaitRing();
        final active = harness.center.active;
        expect(active?.roomId, dm);
        expect(active?.direction, CallDirection.incoming);
        expect(screens, hasLength(1));
        expect(harness.log, isNot(contains('start $dm')));
        expect(harness.log, isNot(contains('ask microphone')));
        expect(answered(dm), isFalse);
      });

      test('is not taken by a ring of another event', () async {
        await awaitRing();
        harness.directory.ring([incoming(eventId: r'$forged')]);
        await settle();
        await settle();
        expect(answered(dm), isFalse);
        expect(harness.log, isNot(contains('start $dm')));
        expect(harness.center.active?.roomId, dm);
      });

      test('is taken once sync brings the ring it is for', () async {
        await awaitRing();
        final waiting = harness.center.active;
        harness.directory.ring([incoming()]);
        await settle();
        await settle();
        expect(harness.system.log, contains('answer $dm \$ring'));
        expect(harness.log, contains('start $dm'));
        expect(harness.center.active, same(waiting));
        expect(screens, hasLength(1));
        expect(harness.system.log, isNot(contains('abandon answer $dm')));
      });

      test('tells the system before asking for the microphone, both only '
          'once the ring came', () async {
        final dialog = Completer<void>();
        harness.microphone.dialog = dialog;
        await awaitRing();
        expect(harness.log, isNot(contains('ask microphone')));
        expect(harness.system.log, isNot(contains('answer $dm \$ring')));
        harness.directory.ring([incoming()]);
        await settle();
        await settle();
        expect(harness.log, contains('ask microphone'));
        expect(harness.system.log, contains('answer $dm \$ring'));
        expect(harness.log, isNot(contains('start $dm')));
        dialog.complete();
        await settle();
        await settle();
        expect(harness.log, contains('start $dm'));
      });

      test('is given up when the user hangs up, also to the system', () async {
        await awaitRing();
        await harness.center.hangUp();
        await settle();
        expect(harness.center.active, isNull);
        expect(harness.system.log, contains('abandon answer $dm'));
        expect(harness.system.log, isNot(contains('end $dm local')));
        expect(harness.system.pending, isNull);
        harness.directory.ring([incoming()]);
        await settle();
        await settle();
        expect(answered(dm), isFalse);
        expect(harness.center.active, isNull);
      });

      test('gives way to a call the user starts, which the ring that comes '
          'later does not take over', () async {
        await awaitRing();
        await harness.center.call(group);
        await settle();
        expect(harness.system.log, contains('abandon answer $dm'));
        harness.directory.ring([incoming()]);
        await settle();
        await settle();
        expect(answered(dm), isFalse);
        expect(harness.center.active?.roomId, group);
        expect(harness.log, isNot(contains('leave $group')));
      });

      test('gives way to another ring the user answers', () async {
        await awaitRing();
        harness.directory.ring([incoming(roomId: group, eventId: r'$other')]);
        await settle();
        await harness.center.answer(harness.center.ringing.single);
        await settle();
        expect(harness.system.log, contains('abandon answer $dm'));
        expect(harness.center.active?.roomId, group);
        harness.directory.ring([
          incoming(roomId: group, eventId: r'$other'),
          incoming(),
        ]);
        await settle();
        await settle();
        expect(answered(dm), isFalse);
        expect(harness.center.active?.roomId, group);
      });

      test('is given up when the user declines another ring', () async {
        await awaitRing();
        harness.directory.ring([incoming(roomId: group, eventId: r'$other')]);
        await settle();
        await harness.center.decline(harness.center.ringing.single);
        await settle();
        expect(harness.system.log, contains('abandon answer $dm'));
        expect(harness.center.active, isNull);
        harness.directory.ring([incoming()]);
        await settle();
        await settle();
        expect(answered(dm), isFalse);
      });
    });

    test('with calls off, an answer left from before is given up', () async {
      const pending = TelecomCall(
        roomId: dm,
        accountId: me,
        name: 'Bob',
        eventId: r'$ring',
      );
      harness.system.pending = pending;
      harness.center.enabled = false;
      await harness.center.start();
      await act(TelecomAnswerPending(pending));
      expect(harness.center.active, isNull);
      expect(harness.system.log, ['abandon answer $dm']);
    });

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

  group('a call starts to play', () {
    const earpiece = TelecomRoute(
      id: 'e',
      name: 'Earpiece',
      kind: TelecomRouteKind.earpiece,
    );
    const speaker = TelecomRoute(
      id: 's',
      name: 'Speaker',
      kind: TelecomRouteKind.speaker,
    );
    const headset = TelecomRoute(
      id: 'b',
      name: 'Buds',
      kind: TelecomRouteKind.bluetooth,
    );
    const wired = TelecomRoute(
      id: 'w',
      name: 'Headset',
      kind: TelecomRouteKind.wiredHeadset,
    );

    Future<void> told(List<TelecomRoute> routes, String? current) async {
      harness.system.actionController.add(
        TelecomRoutes(me, dm, routes: routes, current: current),
      );
      await settle();
    }

    List<String> routed() => [
      for (final entry in harness.system.log)
        if (entry.startsWith('route ')) entry,
    ];

    test('at the ear for a voice call and aloud with the camera', () {
      const both = [earpiece, speaker];
      expect(defaultRouteOf(both, video: false), earpiece);
      expect(defaultRouteOf(both, video: true), speaker);
      expect(defaultRouteOf(const [speaker], video: false), isNull);
      expect(defaultRouteOf(const [], video: true), isNull);
    });

    test('at the headset the user wears, whatever the call', () {
      for (final worn in [headset, wired]) {
        for (final video in [false, true]) {
          expect(defaultRouteOf([earpiece, speaker, worn], video: video), null);
        }
      }
    });

    test('a voice call the system plays aloud goes to the ear', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [earpiece, speaker], 's');
      expect(routed(), ['route $dm e']);
    });

    test('a video call the system plays at the ear goes aloud', () async {
      await harness.center.start();
      await harness.center.call(dm, video: true);
      await told(const [earpiece, speaker], 'e');
      expect(routed(), ['route $dm s']);
    });

    test('where it should play already, nothing is asked', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [earpiece, speaker], 'e');
      expect(routed(), isEmpty);
    });

    test('only once: what the user chose after stays', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [], null);
      await told(const [earpiece, speaker], 'e');
      await told(const [earpiece, speaker], 's');
      await told(const [earpiece, speaker, headset], 's');
      await told(const [earpiece, speaker], 's');
      expect(routed(), isEmpty);
    });

    test('a voice call waits for the earpiece listed late', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [speaker], 's');
      expect(routed(), isEmpty);
      await told(const [earpiece, speaker], 's');
      expect(routed(), ['route $dm e']);
      await told(const [earpiece, speaker], 's');
      expect(routed(), ['route $dm e']);
    });

    test('a video call waits for the speaker listed late', () async {
      await harness.center.start();
      await harness.center.call(dm, video: true);
      await told(const [earpiece], 'e');
      expect(routed(), isEmpty);
      await told(const [earpiece, speaker], 'e');
      expect(routed(), ['route $dm s']);
    });

    test('what the user chose while it waited stays', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [speaker], 's');
      await harness.center.setRoute(speaker);
      await told(const [earpiece, speaker], 's');
      expect(routed(), ['route $dm s']);
    });

    test('a headset worn settles it, also once taken off', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [speaker, headset], 'b');
      await told(const [earpiece, speaker], 's');
      expect(routed(), isEmpty);
    });

    test('without the microphone as with it', () async {
      harness.microphone.allowed = false;
      await harness.center.start();
      await harness.center.call(dm);
      expect(harness.center.active!.microphoneDenied, isTrue);
      await told(const [earpiece, speaker], 's');
      expect(routed(), ['route $dm e']);
      await harness.center.setRoute(speaker);
      expect(routed(), ['route $dm e', 'route $dm s']);
    });

    test('muted as speaking', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await harness.center.setMicrophoneEnabled(false);
      await told(const [earpiece, speaker], 's');
      await harness.center.setRoute(speaker);
      expect(routed(), ['route $dm e', 'route $dm s']);
    });

    test('a route gone when chosen is the system\'s to tell', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [earpiece, speaker, headset], 'b');
      harness.system.routeFailure = const CallRouteGone();
      await harness.center.setRoute(headset);
      expect(harness.center.active!.routeRefused, isFalse);
    });

    test('a route the system refuses is told of until the next', () async {
      await harness.center.start();
      await harness.center.call(dm);
      final call = harness.center.active!;
      await told(const [earpiece, speaker], 'e');
      harness.system.routeFailure = const CallRouteRefused();
      await harness.center.setRoute(speaker);
      expect(call.routeRefused, isTrue);
      await told(const [earpiece, speaker], 'e');
      expect(call.routeRefused, isFalse);

      await harness.center.setRoute(speaker);
      expect(call.routeRefused, isTrue);
      harness.system.routeFailure = null;
      await harness.center.setRoute(speaker);
      expect(call.routeRefused, isFalse);
    });

    test('a refusal of what nobody chose is not told of', () async {
      await harness.center.start();
      await harness.center.call(dm);
      harness.system.routeFailure = const CallRouteRefused();
      await told(const [earpiece, speaker], 's');
      expect(routed(), ['route $dm e']);
      expect(harness.center.active!.routeRefused, isFalse);
    });

    test('the camera going on takes the call from the ear', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [earpiece, speaker], 'e');
      await harness.center.setCameraEnabled(true);
      expect(routed(), ['route $dm s']);
      await told(const [earpiece, speaker], 's');
      await harness.center.setCameraEnabled(false);
      expect(routed(), ['route $dm s']);
    });

    test('the camera going on leaves a headset or the speaker', () async {
      await harness.center.start();
      await harness.center.call(dm);
      await told(const [earpiece, speaker, headset], 'b');
      await harness.center.setCameraEnabled(true);
      await told(const [earpiece, speaker], 's');
      await harness.center.setCameraEnabled(true);
      expect(routed(), isEmpty);
    });
  });

  test('the notification of a call in progress tells voice from video', () {
    final labels = telecomLabelsOf(
      lookupAppLocalizations(const Locale('en')),
      const TelecomCall(roomId: dm, accountId: me, name: 'Bob', video: true),
    );
    expect(labels.ongoing, 'Voice call in progress');
    expect(labels.ongoingVideo, 'Video call in progress');
    expect(labels.toMap()['ongoingVideo'], 'Video call in progress');
  });

  group('the system shows as a video call', () {
    bool video() => harness.system.reported.single.video;
    List<String> videoChanges() => [
      for (final entry in harness.system.log)
        if (entry.startsWith('video ')) entry,
    ];

    test('a call started with the camera', () async {
      await harness.center.call(dm, video: true);
      expect(video(), isTrue);
    });

    test('not a call started without it', () async {
      await harness.center.call(dm);
      expect(video(), isFalse);
    });

    test(
      'not a video call answered, which goes on without the camera',
      () async {
        await harness.center.answer(incoming(intent: CallIntent.video));
        expect(video(), isFalse);
      },
    );

    test('a call while its camera is on, and not after', () async {
      await harness.center.call(dm);
      final media = harness.media.single;
      final session = callSession(own: OwnCallState.joined);
      media.tell(mediaState(session: session));
      await harness.center.setCameraEnabled(true);
      media.tell(mediaState(session: session, cameraWanted: true));
      await harness.center.setCameraEnabled(false);
      media.tell(mediaState(session: session));
      expect(videoChanges(), ['video $dm true', 'video $dm false']);
    });

    test('not after the media turned the camera off, none left', () async {
      await harness.center.call(dm, video: true);
      final media = harness.media.single;
      final session = callSession(own: OwnCallState.joined);
      media.tell(mediaState(session: session, cameraWanted: true));
      media.tell(mediaState(session: session));
      expect(videoChanges(), ['video $dm false']);
    });

    test('a call whose camera sends, whatever else it tells', () async {
      await harness.center.answer(incoming());
      harness.media.single.tell(
        CallMediaState(
          phase: CallMediaPhase.connected,
          session: callSession(own: OwnCallState.joined),
          local: const CallMediaLocal(cameraOn: true, cameraFailed: true),
          devices: mediaState().devices,
        ),
      );
      expect(videoChanges(), ['video $dm true']);
    });

    test('not a call started with a camera that failed to come on', () async {
      await harness.center.call(dm, video: true);
      harness.media.single.tell(
        mediaState(
          session: callSession(own: OwnCallState.joined),
          cameraWanted: true,
          cameraFailed: true,
        ),
      );
      expect(videoChanges(), ['video $dm false']);
    });
  });

  test('the camera filming has the system look at the permissions', () async {
    await harness.center.call(dm);
    final media = harness.media.single;
    void tell({required bool camera}) => media.tell(
      mediaState(
        session: callSession(own: OwnCallState.joined),
        cameraWanted: camera,
      ),
    );
    tell(camera: false);
    expect(harness.system.permissionChecks, 0);
    tell(camera: true);
    tell(camera: true);
    expect(harness.system.permissionChecks, 1);
    tell(camera: false);
    tell(camera: true);
    expect(harness.system.permissionChecks, 2);
  });
}
