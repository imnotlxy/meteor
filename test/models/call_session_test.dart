import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/native/hub.dart';

void main() {
  test('a call session reads as CallSessionData writes it', () {
    final session = CallSession.fromJson({
      'roomId': '!room:localhost',
      'slot': {'status': 'open', 'canOpen': false},
      'mediaEncrypted': false,
      'participants': [
        {
          'userId': '@bob:localhost',
          'deviceId': 'BOB',
          'memberId': 'bob-member',
          'intent': 'video',
          'livekitIdentities': ['@bob:localhost:bob-member'],
          'isOwnDevice': false,
          'joinedAtMillis': 1000,
        },
        {
          'userId': '@me:localhost',
          'deviceId': null,
          'memberId': 'mine',
          'intent': null,
          'livekitIdentities': <Object>[],
          'isOwnDevice': true,
          'joinedAtMillis': 2000,
        },
      ],
      'own': {
        'state': 'failed',
        'intent': 'audio',
        'memberId': null,
        'errorCode': 'forbidden',
      },
      'canJoin': true,
      'membership': {
        'mayPublish': true,
        'membersMayPublish': false,
        'canOpenToMembers': true,
      },
      'capabilities': {
        'delayedLeave': false,
        'stickyMembership': true,
        'sfu': true,
      },
      'ring': {
        'eventId': r'$ring',
        'state': 'unanswered',
        'expiresAtMillis': 91000,
      },
    });

    expect(session.ring?.eventId, r'$ring');
    expect(session.ring?.state, OutgoingRingState.unanswered);
    expect(session.ring?.expiresAt.millisecondsSinceEpoch, 91000);
    expect(session.slot.status, CallSlotStatus.open);
    expect(session.mediaEncrypted, isFalse);
    expect(session.participants.map((p) => p.userId), [
      '@bob:localhost',
      '@me:localhost',
    ]);
    expect(session.participants.first.intent, CallIntent.video);
    expect(session.participants.first.joinedAt.millisecondsSinceEpoch, 1000);
    expect(session.participants.last.deviceId, isNull);
    expect(session.participants.last.isOwnDevice, isTrue);
    expect(session.own.state, OwnCallState.failed);
    expect(session.own.intent, CallIntent.audio);
    expect(session.own.errorCode, HubErrorCode.forbidden);
    expect(session.capabilities?.delayedLeave, isFalse);
    expect(session.capabilities?.stickyMembership, isTrue);
    expect(session.membership.mayPublish, isTrue);
    expect(session.membership.membersMayPublish, isFalse);
    expect(session.membership.canOpenToMembers, isTrue);
  });

  test('capabilities stay unknown until the homeserver was asked', () {
    final session = CallSession.fromJson({
      'roomId': '!room:localhost',
      'slot': {'status': 'absent', 'canOpen': true},
      'mediaEncrypted': true,
      'participants': <Object>[],
      'own': {'state': 'idle'},
      'canJoin': false,
      'membership': {
        'mayPublish': false,
        'membersMayPublish': false,
        'canOpenToMembers': false,
      },
    });

    expect(session.slot.status, CallSlotStatus.absent);
    expect(session.slot.canOpen, isTrue);
    expect(session.own.errorCode, isNull);
    expect(session.capabilities, isNull);
    expect(session.ring, isNull);
  });

  test('a call that ended without hanging up says why', () {
    final session = CallSession.fromJson({
      'roomId': '!room:localhost',
      'slot': {'status': 'encryptionMissing', 'canOpen': true},
      'mediaEncrypted': true,
      'participants': <Object>[],
      'own': {'state': 'ended', 'intent': 'video', 'endReason': 'slotClosed'},
      'canJoin': false,
      'membership': {
        'mayPublish': false,
        'membersMayPublish': false,
        'canOpenToMembers': false,
      },
    });

    expect(session.slot.status, CallSlotStatus.encryptionMissing);
    expect(session.own.state, OwnCallState.ended);
    expect(session.own.endReason, CallEndReason.slotClosed);
  });

  test('every end reason and slot status Rust sends has a Dart value', () {
    expect(
      CallEndReason.values.map((reason) => reason.name),
      containsAll(['slotClosed', 'removedElsewhere']),
    );
    expect(
      CallSlotStatus.values.map((status) => status.name),
      containsAll(['encryptionMissing', 'unknownEncryption']),
    );
    expect(OutgoingRingState.values.map((state) => state.name), [
      'ringing',
      'declined',
      'unanswered',
    ]);
  });

  test('an incoming call reads as IncomingCallData writes it', () {
    final call = IncomingCall.fromJson({
      'roomId': '!room:localhost',
      'eventId': r'$ring',
      'caller': '@bob:localhost',
      'kind': 'ring',
      'intent': 'audio',
      'expiresAtMillis': 91000,
    });

    expect(call.roomId, '!room:localhost');
    expect(call.eventId, r'$ring');
    expect(call.caller, '@bob:localhost');
    expect(call.kind, IncomingCallKind.ring);
    expect(call.intent, CallIntent.audio);
    expect(call.expiresAt, DateTime.fromMillisecondsSinceEpoch(91000));
  });

  test('a group call notifies without saying what it is for', () {
    final call = IncomingCall.fromJson({
      'roomId': '!room:localhost',
      'eventId': r'$notify',
      'caller': '@bob:localhost',
      'kind': 'notification',
      'intent': null,
      'expiresAtMillis': 1,
    });

    expect(call.kind, IncomingCallKind.notification);
    expect(call.intent, isNull);
  });

  test('opening a slot tells whether members are let in', () {
    expect(
      CallSlotOpened.fromJson({'membersMayPublish': false}).membersMayPublish,
      isFalse,
    );
  });
}
