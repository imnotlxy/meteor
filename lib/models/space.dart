import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/models/generated/spaces.g.dart';

export 'package:meteor/models/generated/spaces.g.dart'
    show
        JoinSpaceRoomOutcome,
        LeaveSpaceRoom,
        SpaceJoinAction,
        SpaceJoinRule,
        SpaceRoom,
        SpaceRoomListSnapshot,
        SpaceRoomMembership;

/// What the user interface asks of a [SpaceRoom].
extension SpaceRoomReading on SpaceRoom {
  SpaceRoom withMembership(SpaceRoomMembership membership) {
    return SpaceRoom(
      roomId: roomId,
      name: name,
      canonicalAlias: canonicalAlias,
      topic: topic,
      avatarUrl: avatarUrl,
      isSpace: isSpace,
      joinedMembersCount: joinedMembersCount,
      childrenCount: childrenCount,
      membership: membership,
      joinRule: joinRule,
      joinAction: joinAction,
      suggested: suggested,
      via: via,
    );
  }

  bool get isJoined => membership == SpaceRoomMembership.joined;

  /// Room avatars of rooms this client knows are fetched through the room;
  /// hierarchy-only rooms fall back to plain media downloads.
  bool get isKnownRoom =>
      membership != SpaceRoomMembership.none &&
      membership != SpaceRoomMembership.left;

  String membersLabel(AppLocalizations l10n) =>
      l10n.spaceMemberCount(joinedMembersCount);

  String childrenLabel(AppLocalizations l10n) =>
      l10n.spaceRoomCount(childrenCount);
}

/// A joined room that can be left together with a space (`LeaveSpaceRoomData`).
/// What adding rooms to a space did, mirrored from `AddRoomsToSpaceData`:
/// each room is added on its own, so some may be listed while others failed.
class AddRoomsToSpaceResult {
  final List<String> addedRoomIds;
  final List<String> failedRoomIds;

  /// The first failure, if any.
  final HubException? error;

  const AddRoomsToSpaceResult({
    required this.addedRoomIds,
    required this.failedRoomIds,
    this.error,
  });

  factory AddRoomsToSpaceResult.fromJson(JsonMap json) {
    final failedRoomIds = json.stringList('failedRoomIds');
    return AddRoomsToSpaceResult(
      addedRoomIds: json.stringList('addedRoomIds'),
      failedRoomIds: failedRoomIds,
      error: failedRoomIds.isEmpty
          ? null
          : HubException(
              json.stringOrNull('errorDetails') ?? 'Adding rooms failed',
              code: HubErrorCode.fromJson(json.stringOrNull('errorCode')),
            ),
    );
  }
}
