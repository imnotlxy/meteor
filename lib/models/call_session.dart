import 'package:meteor/models/generated/calls.g.dart';

export 'package:meteor/models/generated/calls.g.dart' show CallSlotStatus;

export 'package:meteor/models/generated/calls.g.dart'
    show
        CallCapabilities,
        CallEndReason,
        CallIntent,
        CallMediaKey,
        CallMembership,
        CallParticipant,
        CallSession,
        CallSlot,
        CallSlotOpened,
        CallToken,
        IncomingCall,
        IncomingCallKind,
        OutgoingRing,
        OutgoingRingState,
        OwnCall,
        OwnCallState;

/// How a [CallMediaKey] reads in a log, which never holds the key itself.
mixin CallMediaKeyText {
  String get roomId;
  String? get participantIdentity;
  int get index;

  @override
  String toString() =>
      'CallMediaKey($roomId, ${participantIdentity ?? 'own'}, $index)';
}
