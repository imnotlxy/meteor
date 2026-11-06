import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/hub.dart';

enum SpaceRoomMembership { joined, invited, knocked, left, banned, none }

enum SpaceJoinRule {
  public,
  invite,
  knock,
  restricted,
  knockRestricted,
  private,
  unknown,
}

/// How the current user can enter a room they are not a member of yet.
enum SpaceJoinAction { join, knock, joinOrKnock, unavailable }

enum JoinSpaceRoomOutcome { joined, knocked }

/// A space, or a room or subspace inside one, as listed by the space service
/// or a space's `/hierarchy`. Mirrors `SpaceRoomData` in
/// `native/meteor-dto/src/spaces.rs`.
class SpaceRoom {
  final String roomId;
  final String name;
  final String? canonicalAlias;
  final String? topic;
  final String? avatarUrl;
  final bool isSpace;
  final int joinedMembersCount;
  final int childrenCount;
  final SpaceRoomMembership membership;
  final SpaceJoinRule joinRule;
  final SpaceJoinAction joinAction;
  final bool suggested;
  final List<String> via;

  const SpaceRoom({
    required this.roomId,
    required this.name,
    this.canonicalAlias,
    this.topic,
    this.avatarUrl,
    this.isSpace = false,
    this.joinedMembersCount = 0,
    this.childrenCount = 0,
    this.membership = SpaceRoomMembership.none,
    this.joinRule = SpaceJoinRule.unknown,
    this.joinAction = SpaceJoinAction.join,
    this.suggested = false,
    this.via = const [],
  });

  factory SpaceRoom.fromJson(JsonMap json) {
    return SpaceRoom(
      roomId: json.string('roomId'),
      name: json.string('name'),
      canonicalAlias: json.stringOrNull('canonicalAlias'),
      topic: json.stringOrNull('topic'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      isSpace: json.boolean('isSpace'),
      joinedMembersCount: json.integer('joinedMembersCount'),
      childrenCount: json.integer('childrenCount'),
      membership: enumFromJson(
        SpaceRoomMembership.values,
        json.string('membership'),
      ),
      joinRule: enumFromJson(SpaceJoinRule.values, json.string('joinRule')),
      joinAction: enumFromJson(
        SpaceJoinAction.values,
        json.string('joinAction'),
      ),
      suggested: json.boolean('suggested'),
      via: json.stringList('via'),
    );
  }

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

/// A snapshot of an opened space room list (`SpaceRoomListData`).
class SpaceRoomListSnapshot {
  final String spaceId;
  final SpaceRoom? space;
  final List<SpaceRoom> rooms;
  final bool isLoading;
  final bool endReached;

  /// Whether the user may add rooms to the space.
  final bool canManageChildren;

  const SpaceRoomListSnapshot({
    required this.spaceId,
    this.space,
    this.rooms = const [],
    this.isLoading = false,
    this.endReached = false,
    this.canManageChildren = false,
  });

  factory SpaceRoomListSnapshot.fromJson(JsonMap json) {
    final space = json.mapOrNull('space');
    return SpaceRoomListSnapshot(
      spaceId: json.string('spaceId'),
      space: space == null ? null : SpaceRoom.fromJson(space),
      rooms: json.list('rooms', SpaceRoom.fromJson),
      isLoading: json.boolean('isLoading'),
      endReached: json.boolean('endReached'),
      canManageChildren: json.boolean('canManageChildren'),
    );
  }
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
              code: HubErrorCode.fromWire(json.stringOrNull('errorCode')),
            ),
    );
  }
}

class LeaveSpaceRoom {
  final SpaceRoom room;

  /// Leaving would leave the room without any joined administrator.
  final bool isLastOwner;

  const LeaveSpaceRoom({required this.room, required this.isLastOwner});

  factory LeaveSpaceRoom.fromJson(JsonMap json) {
    return LeaveSpaceRoom(
      room: SpaceRoom.fromJson(json.mapOrNull('room')!),
      isLastOwner: json.boolean('isLastOwner'),
    );
  }
}
