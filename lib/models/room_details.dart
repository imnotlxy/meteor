import 'package:meteor/models/json.dart';
import 'package:meteor/models/room_summary.dart';

/// Room-level metadata for the room details page, including the current
/// user's per-room nickname (the `displayname` of their `m.room.member` state)
/// and which parts of the room profile they may edit.
class RoomDetails {
  final String id;

  /// The name to show, computed from the members when the room has none.
  final String name;

  /// The room's own name, which is what editing the name changes.
  final String? explicitName;

  /// The address people share the room by, shown in place of its ID.
  final String? canonicalAlias;
  final String? topic;

  /// The avatar to show, the other member's in a direct chat.
  final String? avatarUrl;

  /// The room's own avatar, which is what editing the avatar changes even in
  /// a direct chat.
  final String? roomAvatarUrl;
  final bool isEncrypted;
  final bool isDirect;

  final DirectPartner? directPartner;
  final int joinedMembersCount;
  final String? myRoomNickname;
  final String? myGlobalDisplayName;
  final RoomNotificationMode notificationMode;
  final RoomProfilePermissions profilePermissions;

  /// Offered when the user may upgrade the room to the version the server
  /// recommends.
  final RoomUpgradeOffer? upgrade;

  const RoomDetails({
    required this.id,
    required this.name,
    this.explicitName,
    this.canonicalAlias,
    this.topic,
    this.avatarUrl,
    this.roomAvatarUrl,
    required this.isEncrypted,
    required this.isDirect,
    this.directPartner,
    required this.joinedMembersCount,
    this.myRoomNickname,
    this.myGlobalDisplayName,
    this.notificationMode = RoomNotificationMode.allMessages,
    this.profilePermissions = RoomProfilePermissions.none,
    this.upgrade,
  });

  bool get hasRoomAvatar => roomAvatarUrl != null;

  /// Whether the nickname in this room differs from the account-wide name.
  bool get hasCustomRoomNickname =>
      myRoomNickname != null && myRoomNickname != myGlobalDisplayName;

  RoomDetails withNotificationMode(RoomNotificationMode notificationMode) {
    return RoomDetails(
      id: id,
      name: name,
      explicitName: explicitName,
      canonicalAlias: canonicalAlias,
      topic: topic,
      avatarUrl: avatarUrl,
      roomAvatarUrl: roomAvatarUrl,
      isEncrypted: isEncrypted,
      isDirect: isDirect,
      directPartner: directPartner,
      joinedMembersCount: joinedMembersCount,
      myRoomNickname: myRoomNickname,
      myGlobalDisplayName: myGlobalDisplayName,
      notificationMode: notificationMode,
      profilePermissions: profilePermissions,
      upgrade: upgrade,
    );
  }

  /// Decodes `RoomDetailsData` from `native/meteor-dto/src/rooms.rs`.
  factory RoomDetails.fromJson(JsonMap json) {
    return RoomDetails(
      id: json.string('id'),
      name: json.string('name'),
      explicitName: json.stringOrNull('explicitName'),
      canonicalAlias: json.stringOrNull('canonicalAlias'),
      topic: json.stringOrNull('topic'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      roomAvatarUrl: json.stringOrNull('roomAvatarUrl'),
      isEncrypted: json.boolean('isEncrypted'),
      isDirect: json.boolean('isDirect'),
      directPartner: DirectPartner.fromJsonOrNull(
        json.mapOrNull('directPartner'),
      ),
      joinedMembersCount: json.integer('joinedMembersCount'),
      myRoomNickname: json.stringOrNull('myRoomNickname'),
      myGlobalDisplayName: json.stringOrNull('myGlobalDisplayName'),
      notificationMode: enumFromJson(
        RoomNotificationMode.values,
        json.string('notificationMode'),
      ),
      profilePermissions: RoomProfilePermissions.fromJson(
        json['profilePermissions'] as JsonMap,
      ),
      upgrade: switch (json.mapOrNull('upgrade')) {
        final upgrade? => RoomUpgradeOffer.fromJson(upgrade),
        null => null,
      },
    );
  }
}

/// Which parts of the room profile the current user's power level allows
/// changing.
class RoomProfilePermissions {
  final bool canEditName;
  final bool canEditTopic;
  final bool canEditAvatar;

  static const none = RoomProfilePermissions(
    canEditName: false,
    canEditTopic: false,
    canEditAvatar: false,
  );

  const RoomProfilePermissions({
    required this.canEditName,
    required this.canEditTopic,
    required this.canEditAvatar,
  });

  bool get canEditAny => canEditName || canEditTopic || canEditAvatar;

  /// Decodes `RoomProfilePermissionsData` from `native/meteor-dto/src/rooms.rs`.
  factory RoomProfilePermissions.fromJson(JsonMap json) {
    return RoomProfilePermissions(
      canEditName: json.boolean('canEditName'),
      canEditTopic: json.boolean('canEditTopic'),
      canEditAvatar: json.boolean('canEditAvatar'),
    );
  }
}

/// The room version a room is on and the one an upgrade would move it to.
class RoomUpgradeOffer {
  final String currentVersion;
  final String targetVersion;

  const RoomUpgradeOffer({
    required this.currentVersion,
    required this.targetVersion,
  });

  /// Decodes `RoomUpgradeOfferData` from `native/meteor-dto/src/rooms.rs`.
  factory RoomUpgradeOffer.fromJson(JsonMap json) => RoomUpgradeOffer(
    currentVersion: json.string('currentVersion'),
    targetVersion: json.string('targetVersion'),
  );
}
