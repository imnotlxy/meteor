import 'package:meteor/models/json.dart';
import 'package:meteor/models/space.dart';

/// A pending request to join a room ("knock"), with what the current user's
/// power level allows doing with it. Mirrors `KnockRequestData` in
/// `native/meteor-dto/src/knocks.rs`.
class KnockRequest {
  /// The knock event; a later knock by the same user is a new request.
  final String eventId;
  final String userId;
  final String? displayName;
  final String? avatarUrl;
  final String? reason;
  final DateTime? timestamp;
  final bool isSeen;
  final bool canAccept;
  final bool canDecline;
  final bool canBan;

  const KnockRequest({
    required this.eventId,
    required this.userId,
    this.displayName,
    this.avatarUrl,
    this.reason,
    this.timestamp,
    this.isSeen = false,
    this.canAccept = false,
    this.canDecline = false,
    this.canBan = false,
  });

  factory KnockRequest.fromJson(JsonMap json) {
    final timestampMillis = json.integerOrNull('timestampMillis');
    return KnockRequest(
      eventId: json.string('eventId'),
      userId: json.string('userId'),
      displayName: json.stringOrNull('displayName'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      reason: json.stringOrNull('reason'),
      timestamp: timestampMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(timestampMillis),
      isSeen: json.boolean('isSeen'),
      canAccept: json.boolean('canAccept'),
      canDecline: json.boolean('canDecline'),
      canBan: json.boolean('canBan'),
    );
  }

  String get name => displayName ?? userId;

  bool get canAnswer => canAccept || canDecline || canBan;
}

/// The pending requests to join a room, newest first. Empty while the room
/// does not accept knocks or the user may not answer them.
class KnockRequests {
  final String roomId;
  final List<KnockRequest> requests;

  const KnockRequests({required this.roomId, this.requests = const []});

  factory KnockRequests.fromJson(JsonMap json) {
    return KnockRequests(
      roomId: json.string('roomId'),
      requests: json.list('requests', KnockRequest.fromJson),
    );
  }

  List<KnockRequest> get answerable =>
      requests.where((request) => request.canAnswer).toList();

  /// What the banner announces: requests not dismissed or looked at yet.
  List<KnockRequest> get unseenAnswerable =>
      answerable.where((request) => !request.isSeen).toList();
}

/// The user's own membership of a room changed through sync or one of their
/// own commands, e.g. a knock was answered.
class OwnMembershipChange {
  final String roomId;
  final SpaceRoomMembership membership;

  const OwnMembershipChange({required this.roomId, required this.membership});

  factory OwnMembershipChange.fromJson(JsonMap json) {
    return OwnMembershipChange(
      roomId: json.string('roomId'),
      membership: enumFromJson(
        SpaceRoomMembership.values,
        json.string('membership'),
      ),
    );
  }
}

/// Where asking to join a room left the user; a room that lets space
/// members in may have been joined right away.
class KnockOutcome {
  final String roomId;
  final JoinSpaceRoomOutcome outcome;

  const KnockOutcome({required this.roomId, required this.outcome});

  factory KnockOutcome.fromJson(JsonMap json) {
    return KnockOutcome(
      roomId: json.string('roomId'),
      outcome: enumFromJson(
        JoinSpaceRoomOutcome.values,
        json.string('outcome'),
      ),
    );
  }
}
