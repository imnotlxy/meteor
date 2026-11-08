import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/hub.dart';

/// Mirrors `CallSlotStatusData` in `native/meteor-dto/src/calls.rs`.
enum CallSlotStatus {
  /// The room was never opened for calls; one going on anyway can be joined.
  absent,
  open,
  closed,

  /// Open, but without the encryption an encrypted room's call needs, so it
  /// counts as closed until it is opened again.
  encryptionMissing,

  /// Open with an encryption Meteor doesn't know, so it can't join.
  unknownEncryption,
}

enum CallIntent { audio, video }

/// Mirrors `OwnCallStateData`.
enum OwnCallState { idle, joining, joined, leaving, failed, ended }

/// Why the call ended without this device hanging up. Mirrors
/// `CallEndReasonData`.
enum CallEndReason {
  /// The room was closed for calls.
  slotClosed,

  /// Another device of the user, or a moderator, ended the membership.
  removedElsewhere,
}

/// Whether the room is open for calls, and whether the user may open it.
class CallSlot {
  final CallSlotStatus status;
  final bool canOpen;

  const CallSlot({required this.status, required this.canOpen});

  factory CallSlot.fromJson(JsonMap json) => CallSlot(
    status: enumFromJson(CallSlotStatus.values, json.string('status')),
    canOpen: json.boolean('canOpen'),
  );
}

/// One device in a room's call. Mirrors `CallParticipantData`.
class CallParticipant {
  final String userId;
  final String? deviceId;
  final String memberId;
  final CallIntent? intent;

  /// The identities its media may arrive under on the SFU, the likeliest
  /// first.
  final List<String> livekitIdentities;
  final bool isOwnDevice;
  final DateTime joinedAt;

  const CallParticipant({
    required this.userId,
    required this.deviceId,
    required this.memberId,
    required this.intent,
    required this.livekitIdentities,
    required this.isOwnDevice,
    required this.joinedAt,
  });

  factory CallParticipant.fromJson(JsonMap json) {
    final intent = json.stringOrNull('intent');
    return CallParticipant(
      userId: json.string('userId'),
      deviceId: json.stringOrNull('deviceId'),
      memberId: json.string('memberId'),
      intent: intent == null ? null : enumFromJson(CallIntent.values, intent),
      livekitIdentities: json.stringList('livekitIdentities'),
      isOwnDevice: json.boolean('isOwnDevice'),
      joinedAt: DateTime.fromMillisecondsSinceEpoch(
        json.integer('joinedAtMillis'),
      ),
    );
  }
}

/// Where this device is with the room's call. Mirrors `OwnCallData`.
class OwnCall {
  final OwnCallState state;
  final CallIntent? intent;
  final String? memberId;

  /// Why the last join failed, or why joining again after the membership was
  /// lost keeps failing.
  final HubErrorCode? errorCode;

  /// Set while [state] is [OwnCallState.ended].
  final CallEndReason? endReason;

  const OwnCall({
    required this.state,
    this.intent,
    this.memberId,
    this.errorCode,
    this.endReason,
  });

  factory OwnCall.fromJson(JsonMap json) {
    final intent = json.stringOrNull('intent');
    final errorCode = json.stringOrNull('errorCode');
    final endReason = json.stringOrNull('endReason');
    return OwnCall(
      state: enumFromJson(OwnCallState.values, json.string('state')),
      intent: intent == null ? null : enumFromJson(CallIntent.values, intent),
      memberId: json.stringOrNull('memberId'),
      errorCode: errorCode == null ? null : HubErrorCode.fromWire(errorCode),
      endReason: endReason == null
          ? null
          : enumFromJson(CallEndReason.values, endReason),
    );
  }
}

/// What the homeserver offers calls. Without [delayedLeave], a member whose
/// device drops out stays until its membership runs out.
class CallCapabilities {
  final bool delayedLeave;
  final bool stickyMembership;
  final bool sfu;

  const CallCapabilities({
    required this.delayedLeave,
    required this.stickyMembership,
    required this.sfu,
  });

  factory CallCapabilities.fromJson(JsonMap json) => CallCapabilities(
    delayedLeave: json.boolean('delayedLeave'),
    stickyMembership: json.boolean('stickyMembership'),
    sfu: json.boolean('sfu'),
  );
}

/// The call of a room: who is in it, whether this device is, and whether it
/// may join or start it. Mirrors `CallSessionData`.
class CallSession {
  final String roomId;
  final CallSlot slot;

  /// `false` in rooms that aren't encrypted, which the user is warned of.
  final bool mediaEncrypted;

  /// In the order they joined.
  final List<CallParticipant> participants;
  final OwnCall own;
  final bool canJoin;

  /// `null` until the homeserver was asked.
  final CallCapabilities? capabilities;

  const CallSession({
    required this.roomId,
    required this.slot,
    required this.mediaEncrypted,
    required this.participants,
    required this.own,
    required this.canJoin,
    this.capabilities,
  });

  factory CallSession.fromJson(JsonMap json) {
    final capabilities = json.mapOrNull('capabilities');
    return CallSession(
      roomId: json.string('roomId'),
      slot: CallSlot.fromJson(json['slot'] as JsonMap),
      mediaEncrypted: json.boolean('mediaEncrypted'),
      participants: json.list('participants', CallParticipant.fromJson),
      own: OwnCall.fromJson(json['own'] as JsonMap),
      canJoin: json.boolean('canJoin'),
      capabilities: capabilities == null
          ? null
          : CallCapabilities.fromJson(capabilities),
    );
  }
}

/// A token for the SFU of this device's membership. Mirrors `CallTokenData`.
class CallToken {
  final String url;
  final String jwt;
  final String identity;
  final String livekitRoom;

  const CallToken({
    required this.url,
    required this.jwt,
    required this.identity,
    required this.livekitRoom,
  });

  factory CallToken.fromJson(JsonMap json) => CallToken(
    url: json.string('url'),
    jwt: json.string('jwt'),
    identity: json.string('identity'),
    livekitRoom: json.string('livekitRoom'),
  );
}
