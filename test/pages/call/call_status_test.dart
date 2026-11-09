import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/pages/call/call_page.dart';
import 'package:meteor/pages/call/call_status.dart';
import 'package:meteor/pages/call/call_widgets.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/native/hub.dart';

import 'call_fakes.dart';

CallStatus statusOf(
  CallMediaState media, {
  CallDirection direction = CallDirection.outgoing,
  HubErrorCode? joinError,
  CallEnd? end,
}) => callStatusOf(
  media: media,
  direction: direction,
  joinError: joinError,
  end: end,
);

void main() {
  group('callStatusOf', () {
    test('connects until this device is in the call', () {
      expect(statusOf(mediaState()).stage, CallStage.connecting);
      expect(
        statusOf(mediaState(session: callSession(own: OwnCallState.joining)))
            .stage,
        CallStage.connecting,
      );
    });

    test('rings out in a call it started that nobody else is in', () {
      final media = mediaState(
        session: callSession(own: OwnCallState.joined),
        phase: CallMediaPhase.connected,
      );
      expect(statusOf(media).stage, CallStage.ringing);
      expect(
        statusOf(media, direction: CallDirection.incoming).stage,
        CallStage.waiting,
      );
    });

    test('is in the call once someone else is and the media connected', () {
      final joined = callSession(own: OwnCallState.joined, others: [bob]);
      expect(
        statusOf(mediaState(session: joined, phase: CallMediaPhase.connected))
            .stage,
        CallStage.inCall,
      );
      expect(
        statusOf(mediaState(session: joined, phase: CallMediaPhase.connecting))
            .stage,
        CallStage.connecting,
      );
      expect(
        statusOf(
          mediaState(session: joined, phase: CallMediaPhase.reconnecting),
        ).stage,
        CallStage.reconnecting,
      );
    });

    test('fails with the join error, Rust\'s or the one of the command', () {
      final failed = statusOf(
        mediaState(
          session: callSession(
            own: OwnCallState.failed,
            errorCode: HubErrorCode.forbidden,
          ),
        ),
      );
      expect(failed.stage, CallStage.failed);
      expect((failed.failure! as CallJoinFailure).code, HubErrorCode.forbidden);
      final command = statusOf(mediaState(), joinError: HubErrorCode.network);
      expect((command.failure! as CallJoinFailure).code, HubErrorCode.network);
    });

    test('fails with what failed of the media', () {
      final status = statusOf(
        mediaState(
          session: callSession(own: OwnCallState.joined, others: [bob]),
          phase: CallMediaPhase.failed,
          failure: CallMediaFailure.noAudioService,
        ),
      );
      expect(status.stage, CallStage.failed);
      expect(
        (status.failure! as CallMediaFailed).failure,
        CallMediaFailure.noAudioService,
      );
    });

    test('stays in the call while the media tries to connect again, saying '
        'why it has not yet', () {
      for (final (others, stage) in [
        ([bob], CallStage.reconnecting),
        (<String>[], CallStage.ringing),
      ]) {
        final status = statusOf(
          mediaState(
            session: callSession(own: OwnCallState.joined, others: others),
            phase: CallMediaPhase.reconnecting,
            failure: CallMediaFailure.sfuUnreachable,
          ),
        );
        expect(status.stage, stage);
        expect(
          (status.failure! as CallMediaFailed).failure,
          CallMediaFailure.sfuUnreachable,
        );
      }
    });

    test('ends over everything else', () {
      final status = statusOf(
        mediaState(
          session: callSession(own: OwnCallState.failed),
          phase: CallMediaPhase.failed,
        ),
        joinError: HubErrorCode.network,
        end: CallEnd.othersLeft,
      );
      expect(status.stage, CallStage.ended);
      expect(status.end, CallEnd.othersLeft);
    });
  });

  group('callEndOf', () {
    CallEnd? endOf(
      CallSession session, {
      bool wasJoined = true,
      bool othersSeen = true,
    }) => callEndOf(session, wasJoined: wasJoined, othersSeen: othersSeen);

    test('ends once everyone else left, but not before anyone came', () {
      final alone = callSession(own: OwnCallState.joined);
      expect(endOf(alone), CallEnd.othersLeft);
      expect(endOf(alone, othersSeen: false), isNull);
      expect(
        endOf(callSession(own: OwnCallState.joined, others: [bob])),
        isNull,
      );
    });

    test('tells why Rust ended the membership', () {
      expect(
        endOf(
          callSession(
            own: OwnCallState.ended,
            endReason: CallEndReason.slotClosed,
          ),
        ),
        CallEnd.slotClosed,
      );
      expect(
        endOf(
          callSession(
            own: OwnCallState.ended,
            endReason: CallEndReason.removedElsewhere,
          ),
        ),
        CallEnd.removedElsewhere,
      );
    });

    test('ends when whoever it rang declined or nobody answered', () {
      for (final own in [OwnCallState.joining, OwnCallState.joined]) {
        CallEnd? of(OutgoingRingState ring) => endOf(
          callSession(own: own, ring: ring),
          wasJoined: false,
          othersSeen: false,
        );
        expect(of(OutgoingRingState.ringing), isNull, reason: '$own');
        expect(of(OutgoingRingState.declined), CallEnd.declined);
        expect(of(OutgoingRingState.unanswered), CallEnd.unanswered);
      }
    });

    test('a membership that went without this device leaving ends it', () {
      expect(endOf(callSession()), CallEnd.removedElsewhere);
      expect(endOf(callSession(), wasJoined: false), isNull);
      expect(endOf(callSession(own: OwnCallState.joining)), isNull);
    });
  });

  group('callEntryOf', () {
    test('starts, joins or goes back to the call', () {
      expect(callEntryOf(callSession()), CallEntry.start);
      expect(callEntryOf(callSession(others: [bob])), CallEntry.join);
      expect(
        callEntryOf(callSession(own: OwnCallState.joined)),
        CallEntry.inCall,
      );
      expect(
        callEntryOf(callSession(own: OwnCallState.joining)),
        CallEntry.inCall,
      );
    });

    test('lets those who may open a closed room for calls', () {
      for (final status in [
        CallSlotStatus.absent,
        CallSlotStatus.closed,
        CallSlotStatus.encryptionMissing,
      ]) {
        expect(
          callEntryOf(callSession(slot: status, canJoin: false, canOpen: true)),
          CallEntry.openSlot,
          reason: '$status',
        );
        expect(
          callEntryOf(callSession(slot: status, canJoin: false)),
          CallEntry.notOpened,
          reason: '$status',
        );
      }
    });

    test('tells a user kept out from one whose admins have yet to let '
        'members in', () {
      expect(
        callEntryOf(callSession(canJoin: false, mayPublish: false)),
        CallEntry.keptOut,
      );
      expect(
        callEntryOf(
          callSession(
            canJoin: false,
            mayPublish: false,
            membersMayPublish: false,
          ),
        ),
        CallEntry.notOpened,
      );
      expect(
        callEntryOf(
          callSession(
            canJoin: false,
            mayPublish: false,
            membersMayPublish: false,
            canOpenToMembers: true,
          ),
        ),
        CallEntry.openSlot,
      );
    });

    test('tells of calls nobody here can join', () {
      expect(
        callEntryOf(
          callSession(
            slot: CallSlotStatus.unknownEncryption,
            canJoin: false,
            canOpen: true,
          ),
        ),
        CallEntry.unknownEncryption,
      );
      expect(callEntryOf(callSession(sfu: false)), CallEntry.noSfu);
      expect(callEntryOf(callSession(sfu: true)), CallEntry.start);
    });
  });

  test('the call counts from when the second of the two came', () {
    final early = DateTime(2026, 11, 8, 12);
    final late = DateTime(2026, 11, 8, 12, 5);
    CallSession of(DateTime own, DateTime other) => CallSession(
      roomId: dm,
      slot: const CallSlot(status: CallSlotStatus.open, canOpen: false),
      mediaEncrypted: true,
      participants: [
        participant(me, own: true, joinedAt: own),
        participant(bob, joinedAt: other),
      ],
      own: const OwnCall(state: OwnCallState.joined),
      canJoin: true,
      membership: const CallMembership(
        mayPublish: true,
        membersMayPublish: true,
        canOpenToMembers: false,
      ),
    );
    expect(callConnectedSince(of(early, late)), late);
    expect(callConnectedSince(of(late, early)), late);
    expect(callConnectedSince(callSession(own: OwnCallState.joined)), isNull);
  });

  test('a group call counts on when someone joins or rejoins', () {
    final first = DateTime(2026, 11, 8, 12);
    final own = DateTime(2026, 11, 8, 12, 2);
    final rejoined = DateTime(2026, 11, 8, 12, 9);
    final session = CallSession(
      roomId: dm,
      slot: const CallSlot(status: CallSlotStatus.open, canOpen: false),
      mediaEncrypted: true,
      participants: [
        participant(me, own: true, joinedAt: own),
        participant(bob, joinedAt: rejoined),
        participant('@carol:x', joinedAt: first),
      ],
      own: const OwnCall(state: OwnCallState.joined),
      canJoin: true,
      membership: const CallMembership(
        mayPublish: true,
        membersMayPublish: true,
        canOpenToMembers: false,
      ),
    );
    expect(callConnectedSince(session), own);
  });

  test('a membership this device left behind does not count', () {
    final stale = DateTime(2026, 11, 8, 11);
    final other = DateTime(2026, 11, 8, 11, 30);
    final now = DateTime(2026, 11, 8, 12);
    final session = CallSession(
      roomId: dm,
      slot: const CallSlot(status: CallSlotStatus.open, canOpen: false),
      mediaEncrypted: true,
      participants: [
        participant(me, own: true, joinedAt: stale),
        participant(bob, joinedAt: other),
        participant(me, own: true, joinedAt: now),
      ],
      own: const OwnCall(state: OwnCallState.joined),
      canJoin: true,
      membership: const CallMembership(
        mayPublish: true,
        membersMayPublish: true,
        canOpenToMembers: false,
      ),
    );
    expect(callConnectedSince(session), now);
  });

  test('durations and SFUs read as people say them', () {
    expect(formatCallDuration(const Duration(seconds: 7)), '0:07');
    expect(
      formatCallDuration(const Duration(minutes: 12, seconds: 3)),
      '12:03',
    );
    expect(
      formatCallDuration(const Duration(hours: 1, minutes: 2, seconds: 3)),
      '1:02:03',
    );
    expect(sfuLabel(Uri.parse('wss://sfu.example.org')), 'sfu.example.org');
    expect(sfuLabel(Uri.parse('ws://127.0.0.1:7880')), '127.0.0.1:7880');
  });
}
