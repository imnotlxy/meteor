// What the call UI shows, worked out from the call session, its media and
// what the user did, apart from the widgets so that every case is testable.
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/native/hub.dart';

enum CallStage {
  /// Getting into the call or onto its SFU.
  connecting,

  /// In a call this device started that nobody else is in yet.
  ringing,

  /// In a call this device answered or joined that nobody else is in.
  waiting,

  inCall,
  reconnecting,
  failed,
  ended,
}

/// Why a call failed, worded by the call screen.
sealed class CallFailure {
  const CallFailure();
}

class CallJoinFailure extends CallFailure {
  const CallJoinFailure(this.code);

  final HubErrorCode? code;
}

class CallMediaFailed extends CallFailure {
  const CallMediaFailed(this.failure);

  final CallMediaFailure failure;
}

class CallStatus {
  final CallStage stage;
  final CallFailure? failure;
  final CallEnd? end;

  const CallStatus(this.stage, {this.failure, this.end});
}

CallStatus callStatusOf({
  required CallMediaState media,
  required CallDirection direction,
  HubErrorCode? joinError,
  CallEnd? end,
}) {
  if (end != null) return CallStatus(CallStage.ended, end: end);
  final session = media.session;
  if (joinError != null) {
    return CallStatus(CallStage.failed, failure: CallJoinFailure(joinError));
  }
  if (session?.own.state == OwnCallState.failed) {
    return CallStatus(
      CallStage.failed,
      failure: CallJoinFailure(session?.own.errorCode),
    );
  }
  if (media.phase == CallMediaPhase.failed) {
    return CallStatus(
      CallStage.failed,
      failure: CallMediaFailed(media.failure ?? CallMediaFailure.media),
    );
  }
  if (session == null || session.own.state != OwnCallState.joined) {
    return const CallStatus(CallStage.connecting);
  }
  // Media that keeps trying to connect again says why it has not yet, with
  // the user still in the call, whoever else is.
  final retrying = media.phase == CallMediaPhase.reconnecting
      ? media.failure
      : null;
  final retryFailure = retrying == null ? null : CallMediaFailed(retrying);
  if (othersIn(session).isEmpty) {
    return CallStatus(
      direction == CallDirection.outgoing
          ? CallStage.ringing
          : CallStage.waiting,
      failure: retryFailure,
    );
  }
  return switch (media.phase) {
    CallMediaPhase.connected => const CallStatus(CallStage.inCall),
    CallMediaPhase.reconnecting => CallStatus(
      CallStage.reconnecting,
      failure: retryFailure,
    ),
    CallMediaPhase.idle ||
    CallMediaPhase.connecting ||
    CallMediaPhase.failed => const CallStatus(CallStage.connecting),
  };
}

/// Since when this device and someone else have both been in the call,
/// which its duration counts from; `null` while nobody else is. In a group,
/// the one who has been there longest counts, so that someone joining or
/// rejoining does not start it over. A membership this device left behind,
/// such as one of a process that was killed, is older than the one it
/// joined with now, so the newest counts.
DateTime? callConnectedSince(CallSession session) {
  final own = session.participants
      .where((p) => p.isOwnDevice)
      .map((p) => p.joinedAt);
  final others = othersIn(session).map((p) => p.joinedAt);
  if (own.isEmpty || others.isEmpty) return null;
  final joined = own.reduce((a, b) => a.isAfter(b) ? a : b);
  final first = others.reduce((a, b) => a.isBefore(b) ? a : b);
  return joined.isAfter(first) ? joined : first;
}

/// What a room's call button does.
enum CallEntry {
  start,

  /// Someone is in the room's call already.
  join,

  /// This device is in the room's call; the button goes back to it.
  inCall,

  /// The room is not open for calls, which the user may change.
  openSlot,

  /// The room is not open for calls, and only admins and moderators may
  /// change that.
  notOpened,

  /// Members may join calls here, but the user's power level keeps them out.
  keptOut,

  /// The room's calls use a media encryption Meteor doesn't know.
  unknownEncryption,

  /// The homeserver names no SFU.
  noSfu,
}

CallEntry callEntryOf(CallSession session) {
  final own = session.own.state;
  if (own == OwnCallState.joined || own == OwnCallState.joining) {
    return CallEntry.inCall;
  }
  if (session.capabilities?.sfu == false) return CallEntry.noSfu;
  final slot = session.slot;
  if (slot.status == CallSlotStatus.unknownEncryption) {
    return CallEntry.unknownEncryption;
  }
  if (session.canJoin) {
    return othersIn(session).isEmpty ? CallEntry.start : CallEntry.join;
  }
  final membership = session.membership;
  if (slot.status != CallSlotStatus.open) {
    return slot.canOpen ? CallEntry.openSlot : CallEntry.notOpened;
  }
  if (membership.membersMayPublish) return CallEntry.keptOut;
  return membership.canOpenToMembers ? CallEntry.openSlot : CallEntry.notOpened;
}
