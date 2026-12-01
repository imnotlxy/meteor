import 'package:meteor/models/generated/rooms.g.dart';

export 'package:meteor/models/generated/rooms.g.dart'
    show RoomProfilePermissions;

export 'package:meteor/models/generated/rooms.g.dart'
    show RoomDetails, RoomUpgradeOffer;

/// What the user interface asks of a [RoomDetails].
extension RoomDetailsReading on RoomDetails {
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
}

/// What the user interface asks of a [RoomProfilePermissions].
extension RoomProfilePermissionsReading on RoomProfilePermissions {
  bool get canEditAny => canEditName || canEditTopic || canEditAvatar;
}
