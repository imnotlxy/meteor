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

/// Who the power levels let write call memberships, which joining needs.
/// Mirrors `CallMembershipData`. Without [membersMayPublish] an admin has
/// yet to let members into calls; with it, a user who still may not was
/// kept out on purpose.
class CallMembership {
  final bool mayPublish;
  final bool membersMayPublish;

  /// The user may let every member in, which [Hub.openCallSlot] does.
  final bool canOpenToMembers;

  const CallMembership({
    required this.mayPublish,
    required this.membersMayPublish,
    required this.canOpenToMembers,
  });

  factory CallMembership.fromJson(JsonMap json) => CallMembership(
    mayPublish: json.boolean('mayPublish'),
    membersMayPublish: json.boolean('membersMayPublish'),
    canOpenToMembers: json.boolean('canOpenToMembers'),
  );
}

/// What [Hub.openCallSlot] did. Mirrors `CallSlotOpenedData`.
class CallSlotOpened {
  /// `false` when the user may open the slot but not change the power
  /// levels, so that members stay out of calls.
  final bool membersMayPublish;

  const CallSlotOpened({required this.membersMayPublish});

  factory CallSlotOpened.fromJson(JsonMap json) =>
      CallSlotOpened(membersMayPublish: json.boolean('membersMayPublish'));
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

enum OutgoingRingState {
  ringing,

  /// Everyone a direct chat rang declined it.
  declined,

  /// Its lifetime ran out with nobody else in the call.
  unanswered,
}

/// The ring this device sent when it started the call, until someone else
/// is in it. Mirrors `OutgoingRingData`.
class OutgoingRing {
  final String eventId;
  final OutgoingRingState state;
  final DateTime expiresAt;

  const OutgoingRing({
    required this.eventId,
    required this.state,
    required this.expiresAt,
  });

  factory OutgoingRing.fromJson(JsonMap json) => OutgoingRing(
    eventId: json.string('eventId'),
    state: enumFromJson(OutgoingRingState.values, json.string('state')),
    expiresAt: DateTime.fromMillisecondsSinceEpoch(
      json.integer('expiresAtMillis'),
    ),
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
  final CallMembership membership;

  /// `null` until the homeserver was asked.
  final CallCapabilities? capabilities;

  /// The ring this device sent, while it is in the call it started and
  /// nobody else is.
  final OutgoingRing? ring;

  const CallSession({
    required this.roomId,
    required this.slot,
    required this.mediaEncrypted,
    required this.participants,
    required this.own,
    required this.canJoin,
    required this.membership,
    this.capabilities,
    this.ring,
  });

  factory CallSession.fromJson(JsonMap json) {
    final capabilities = json.mapOrNull('capabilities');
    final ring = json.mapOrNull('ring');
    return CallSession(
      roomId: json.string('roomId'),
      slot: CallSlot.fromJson(json['slot'] as JsonMap),
      mediaEncrypted: json.boolean('mediaEncrypted'),
      participants: json.list('participants', CallParticipant.fromJson),
      own: OwnCall.fromJson(json['own'] as JsonMap),
      canJoin: json.boolean('canJoin'),
      membership: CallMembership.fromJson(json['membership'] as JsonMap),
      capabilities: capabilities == null
          ? null
          : CallCapabilities.fromJson(capabilities),
      ring: ring == null ? null : OutgoingRing.fromJson(ring),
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

/// How an incoming call asks to be told of. Mirrors `IncomingCallKindData`.
enum IncomingCallKind {
  /// Audibly, as in a direct chat.
  ring,

  /// Visibly only, as in a group room.
  notification,
}

/// A call someone started and rang the account into: its caller is in the
/// call, and none of the account's devices answered or declined it yet.
/// Answering is joining the room's call. Mirrors `IncomingCallData`.
class IncomingCall {
  final String roomId;

  /// The notification, which declining names.
  final String eventId;
  final String caller;
  final IncomingCallKind kind;

  /// What the caller came for; answering never turns the camera on by
  /// itself.
  final CallIntent? intent;

  /// When it stops ringing unless something stops it first.
  final DateTime expiresAt;

  const IncomingCall({
    required this.roomId,
    required this.eventId,
    required this.caller,
    required this.kind,
    required this.intent,
    required this.expiresAt,
  });

  factory IncomingCall.fromJson(JsonMap json) {
    final intent = json.stringOrNull('intent');
    return IncomingCall(
      roomId: json.string('roomId'),
      eventId: json.string('eventId'),
      caller: json.string('caller'),
      kind: enumFromJson(IncomingCallKind.values, json.string('kind')),
      intent: intent == null ? null : enumFromJson(CallIntent.values, intent),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        json.integer('expiresAtMillis'),
      ),
    );
  }
}

/// A key to decrypt a call participant's media with, or this device's own key
/// to encrypt with from now on. Mirrors `CallMediaKeyData`.
class CallMediaKey {
  final String roomId;

  /// The LiveKit identity of the participant, `null` for this device's own.
  final String? participantIdentity;

  /// Where the key goes in the participant's key ring, from 0 to 255.
  final int index;

  /// Base64 of the raw key.
  final String key;

  /// The key came from a device of a user without cross-signing, which
  /// nobody can vouch for. Never so for this device's own key.
  final bool unverifiedDevice;

  const CallMediaKey({
    required this.roomId,
    required this.participantIdentity,
    required this.index,
    required this.key,
    this.unverifiedDevice = false,
  });

  factory CallMediaKey.fromJson(JsonMap json) => CallMediaKey(
    roomId: json.string('roomId'),
    participantIdentity: json.stringOrNull('participantIdentity'),
    index: json.integer('index'),
    key: json.string('key'),
    unverifiedDevice: json.boolean('unverifiedDevice'),
  );

  @override
  String toString() =>
      'CallMediaKey($roomId, ${participantIdentity ?? 'own'}, $index)';
}
