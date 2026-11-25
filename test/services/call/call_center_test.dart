import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/native/hub.dart';

import '../../pages/call/call_fakes.dart';

void main() {
  late CallHarness harness;

  setUp(() => harness = CallHarness());

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test('a call asks for the microphone, then joins with audio only', () async {
    await harness.center.call(dm);
    expect(harness.log, [
      'ask microphone',
      'start $dm',
      'join $dm audio mic=true camera=false',
    ]);
    expect(harness.center.active?.roomId, dm);
    expect(harness.center.active?.direction, CallDirection.outgoing);
  });

  test('without the microphone the call goes on muted until allowed', () async {
    harness.microphone.allowed = false;
    await harness.center.call(dm);
    expect(harness.log.last, 'join $dm audio mic=false camera=false');
    expect(harness.center.active!.microphoneDenied, isTrue);

    await harness.center.setMicrophoneEnabled(true);
    expect(harness.log, isNot(contains('microphone true')));
    await harness.center.allowMicrophone();
    expect(harness.system.permissionChecks, 0);

    harness.microphone.allowed = true;
    await harness.center.allowMicrophone();
    expect(harness.center.active!.microphoneDenied, isFalse);
    expect(harness.log.last, 'microphone true');
    expect(harness.system.permissionChecks, 1);
  });

  test('answering a video call turns the camera on nonetheless', () async {
    await harness.center.answer(incoming(intent: CallIntent.video));
    expect(harness.log.last, 'join $dm audio mic=true camera=false');
    expect(harness.center.active!.direction, CallDirection.incoming);
  });

  test('the call this device is in does not ring', () async {
    await harness.center.start();
    harness.directory.ring([
      incoming(),
      incoming(roomId: '!other:x', eventId: r'$other'),
    ]);
    await settle();
    expect(harness.center.ringing.map((c) => c.eventId), [r'$ring', r'$other']);

    await harness.center.answer(harness.center.ringing.first);
    expect(harness.center.ringing.map((c) => c.eventId), [r'$other']);
  });

  test('ringing calls that came while the list loaded are kept', () async {
    harness.directory.incoming = [incoming()];
    await harness.center.start();
    expect(harness.center.ringing, hasLength(1));
    harness.directory.ring(const []);
    await settle();
    expect(harness.center.ringing, isEmpty);
  });

  test('declining names the call that rang', () async {
    await harness.center.decline(incoming());
    expect(harness.log, ['decline $dm \$ring']);
  });

  test('a failed join shows, and trying again joins again', () async {
    harness.configure = (media) =>
        media.joinError = const HubException('no', code: HubErrorCode.network);
    await harness.center.call(dm);
    final media = harness.media.single;
    expect(harness.center.active!.joinError, HubErrorCode.network);

    media.joinError = null;
    media.tell(mediaState(session: callSession(own: OwnCallState.failed)));
    await harness.center.retry();
    expect(harness.center.active!.joinError, isNull);
    expect(harness.log.last, 'join $dm audio mic=true camera=false');
  });

  group('trying again joins as the user last left the call', () {
    void failJoins() => harness.configure = (media) =>
        media.joinError = const HubException('no', code: HubErrorCode.network);

    Future<void> retryJoin() async {
      final media = harness.media.single;
      media.joinError = null;
      media.tell(mediaState(session: callSession(own: OwnCallState.failed)));
      await harness.center.retry();
    }

    test('with the camera they turned off after starting with it', () async {
      failJoins();
      await harness.center.call(dm, video: true);
      expect(harness.log.last, 'join $dm video mic=true camera=true');
      await harness.center.setCameraEnabled(false);
      await retryJoin();
      expect(harness.log.last, 'join $dm audio mic=true camera=false');
    });

    test('with the camera they turned on in a voice call', () async {
      failJoins();
      await harness.center.call(dm);
      await harness.center.setCameraEnabled(true);
      await retryJoin();
      expect(harness.log.last, 'join $dm video mic=true camera=true');
    });

    test('muted, once they muted', () async {
      failJoins();
      await harness.center.call(dm);
      await harness.center.setMicrophoneEnabled(false);
      await retryJoin();
      expect(harness.log.last, 'join $dm audio mic=false camera=false');
    });

    test('muted and without the camera, once taken over', () async {
      harness.directory.own = [
        callSession(own: OwnCallState.joined, others: [bob]),
      ];
      await harness.center.start();
      await retryJoin();
      expect(harness.log.last, 'join $dm audio mic=false camera=false');
    });

    test('anew, when the session never loaded', () async {
      await harness.center.call(dm, video: true);
      await harness.center.setCameraEnabled(false);
      await harness.center.retry();
      expect(harness.media, hasLength(2));
      expect(harness.log.last, 'join $dm audio mic=true camera=false');
    });

    test('anew with the camera turned on and muted', () async {
      await harness.center.call(dm);
      await harness.center.setCameraEnabled(true);
      await harness.center.setMicrophoneEnabled(false);
      await harness.center.retry();
      expect(harness.media, hasLength(2));
      expect(harness.log.last, 'join $dm video mic=false camera=true');
    });
  });

  test('trying again after the media failed connects it again', () async {
    await harness.center.call(dm);
    harness.media.single.tell(
      mediaState(
        session: callSession(own: OwnCallState.joined, others: [bob]),
        phase: CallMediaPhase.failed,
        failure: CallMediaFailure.sfuUnreachable,
      ),
    );
    await harness.center.retry();
    expect(harness.log.last, 'retry media $dm');
  });

  test('a session that never loaded is started anew', () async {
    harness.center.screenShown = true;
    final first = harness.center.call(dm);
    harness.media.single.startError = const HubException('down');
    await first;
    expect(harness.center.active!.joinError, HubErrorCode.unknown);
    await harness.center.retry();
    expect(harness.media, hasLength(2));
    expect(harness.media.first.disposed, isTrue);
    expect(harness.log.last, 'join $dm audio mic=true camera=false');
  });

  test('when the other one hangs up, this device leaves too', () async {
    harness.center.screenShown = true;
    await harness.center.call(dm);
    final media = harness.media.single;
    media.tell(
      mediaState(
        session: callSession(own: OwnCallState.joined),
        phase: CallMediaPhase.connected,
      ),
    );
    expect(harness.center.active!.end, isNull, reason: 'still ringing');
    media.tell(
      mediaState(
        session: callSession(own: OwnCallState.joined, others: [bob]),
        phase: CallMediaPhase.connected,
      ),
    );
    expect(harness.center.active!.end, isNull);
    media.tell(
      mediaState(
        session: callSession(own: OwnCallState.joined),
        phase: CallMediaPhase.connected,
      ),
    );
    await settle();
    expect(harness.center.active!.end, CallEnd.othersLeft);
    expect(harness.log.last, 'leave $dm');

    await harness.center.dismiss();
    expect(harness.center.active, isNull);
    expect(media.disposed, isTrue);
  });

  test('a declined ring ends the call and leaves it', () async {
    harness.center.screenShown = true;
    await harness.center.call(dm);
    final media = harness.media.single;
    media.tell(
      mediaState(
        session: callSession(
          own: OwnCallState.joined,
          ring: OutgoingRingState.ringing,
        ),
        phase: CallMediaPhase.connected,
      ),
    );
    expect(harness.center.active!.end, isNull);

    media.tell(
      mediaState(
        session: callSession(
          own: OwnCallState.joined,
          ring: OutgoingRingState.declined,
        ),
        phase: CallMediaPhase.connected,
      ),
    );
    await settle();
    expect(harness.center.active!.end, CallEnd.declined);
    expect(harness.log.last, 'leave $dm');
  });

  test('a ring nobody answered while still joining leaves too', () async {
    harness.center.screenShown = true;
    await harness.center.call(dm);
    harness.media.single.tell(
      mediaState(
        session: callSession(
          own: OwnCallState.joining,
          ring: OutgoingRingState.unanswered,
        ),
      ),
    );
    await settle();
    expect(harness.center.active!.end, CallEnd.unanswered);
    expect(harness.log.last, 'leave $dm');
  });

  test('a call that ends with its screen down is forgotten at once', () async {
    await harness.center.call(dm);
    final media = harness.media.single;
    media.tell(
      mediaState(
        session: callSession(
          own: OwnCallState.ended,
          endReason: CallEndReason.slotClosed,
        ),
      ),
    );
    await settle();
    expect(harness.center.active, isNull);
    expect(media.disposed, isTrue);
    expect(harness.log, isNot(contains('leave $dm')));
  });

  test('hanging up leaves, then lets go of the media', () async {
    await harness.center.call(dm);
    await harness.center.hangUp();
    expect(harness.log.sublist(harness.log.length - 2), [
      'leave $dm',
      'dispose $dm',
    ]);
    expect(harness.center.active, isNull);
  });

  test('answering in another room hangs up the call before', () async {
    await harness.center.call(dm);
    await harness.center.answer(incoming(roomId: '!other:x'));
    expect(harness.center.active!.roomId, '!other:x');
    expect(
      harness.log,
      containsAllInOrder(
        [
          'leave $dm',
          'dispose $dm',
          'join !other:x',
        ].map((entry) => startsWith(entry)),
      ),
    );
  });

  test('hanging up while the session loads does not join after all', () async {
    final gate = Completer<void>();
    harness.configure = (media) => media.startGate = gate;
    final calling = harness.center.call(dm);
    await settle();
    await harness.center.hangUp();
    gate.complete();
    await calling;
    expect(harness.log, isNot(contains(startsWith('join'))));
    expect(harness.center.active, isNull);
  });

  test(
    'answering elsewhere while the session loads joins only there',
    () async {
      final gate = Completer<void>();
      harness.configure = (media) {
        if (media.roomId == dm) media.startGate = gate;
      };
      final calling = harness.center.call(dm);
      await settle();
      await harness.center.answer(incoming(roomId: '!other:x'));
      gate.complete();
      await calling;
      expect(harness.log.where((entry) => entry.startsWith('join')), [
        'join !other:x audio mic=true camera=false',
      ]);
      expect(harness.center.active!.roomId, '!other:x');
    },
  );

  test(
    'a caller hanging up during the microphone prompt is not called back',
    () async {
      harness.center.screenShown = true;
      await harness.center.start();
      harness.directory.ring([incoming()]);
      await settle();
      final dialog = Completer<void>();
      harness.microphone.dialog = dialog;
      harness.configure = (media) => media.started = callSession();
      final answering = harness.center.answer(harness.center.ringing.single);
      await settle();
      harness.directory.ring(const []);
      await settle();
      dialog.complete();
      await answering;
      expect(harness.log, isNot(contains(startsWith('join'))));
      expect(harness.center.active!.end, CallEnd.othersLeft);
    },
  );

  test('answering is told to Rust before the microphone is asked for, '
      'so that hanging up during the prompt leaves it answered', () async {
    harness.center.screenShown = true;
    await harness.center.start();
    harness.directory.ring([incoming()]);
    await settle();
    final dialog = Completer<void>();
    harness.microphone.dialog = dialog;
    final answering = harness.center.answer(harness.center.ringing.single);
    await settle();
    expect(
      harness.log.where(
        (entry) => entry.startsWith('answer') || entry == 'ask microphone',
      ),
      ['answer $dm \$ring', 'ask microphone'],
    );
    await harness.center.hangUp();
    dialog.complete();
    await answering;
    expect(harness.log, isNot(contains(startsWith('join'))));
  });

  test(
    'answering joins a caller whose membership cannot be read yet',
    () async {
      await harness.center.start();
      harness.directory.ring([incoming()]);
      await settle();
      harness.configure = (media) => media.started = callSession();
      await harness.center.answer(harness.center.ringing.single);
      expect(harness.log.last, 'join $dm audio mic=true camera=false');
    },
  );

  test(
    'a call Rust kept this device in through a restart is taken over',
    () async {
      harness.directory.own = [
        callSession(own: OwnCallState.joined, others: [bob]),
        callSession(own: OwnCallState.joined, roomId: '!other:x'),
      ];
      await harness.center.start();
      final call = harness.center.active!;
      expect(call.roomId, dm);
      expect(call.direction, CallDirection.incoming);
      expect(harness.log, ['microphone false', 'start $dm']);
      expect(harness.log, isNot(contains(startsWith('join'))));
      expect(harness.link.left, ['!other:x']);
    },
  );

  test('with calls off, the calls Rust kept this device in through a restart '
      'are left', () async {
    harness.directory.own = [
      callSession(own: OwnCallState.joined, others: [bob]),
      callSession(own: OwnCallState.joined, roomId: '!other:x'),
    ];
    await leaveOwnCalls(harness.directory, harness.link);
    expect(harness.link.left, [dm, '!other:x']);
  });

  test(
    'a call taken over before sync brought its room names it once it does',
    () async {
      const group = '!group:x';
      harness.directory.own = [
        callSession(own: OwnCallState.joined, others: [bob], roomId: group),
      ];
      await harness.center.start();
      await settle();
      final call = harness.center.active!;
      expect(call.room, isNull);
      harness.directory.changeRoom(
        group,
        const CallRoomInfo(name: 'Garden', isDirect: false),
      );
      await settle();
      expect(call.room?.name, 'Garden');
      harness.directory.changeRoom(
        group,
        const CallRoomInfo(name: 'Garden club', isDirect: false),
      );
      await settle();
      expect(call.room?.name, 'Garden club');
    },
  );

  test('without a call kept through a restart nothing is taken over', () async {
    await harness.center.start();
    expect(harness.center.active, isNull);
    expect(harness.media, isEmpty);
  });

  test('calling the room of the call does not start another', () async {
    await harness.center.call(dm);
    await harness.center.call(dm);
    expect(harness.media, hasLength(1));
  });

  test('the room is looked up for the call screen', () async {
    await harness.center.call(dm);
    await settle();
    expect(harness.center.active!.room?.name, 'Bob');
  });
}
