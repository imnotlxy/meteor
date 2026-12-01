import 'package:meteor/models/generated/security.g.dart';

export 'package:meteor/models/generated/security.g.dart'
    show RoomSecurityPermissions;

export 'package:meteor/models/generated/security.g.dart'
    show
        AddedRoomAlias,
        RoomHistoryVisibility,
        RoomJoinRule,
        RoomSecuritySettings,
        SpaceChoice;

/// What the user interface asks of a [RoomSecuritySettings].
extension RoomSecuritySettingsReading on RoomSecuritySettings {
  /// Every address the room is known by: the main one first, then those on
  /// the user's homeserver and the alternatives other servers published.
  List<String> get addresses =>
      {?canonicalAlias, ...?localAliases, ...altAliases}.toList();
}

/// What the user interface asks of a [RoomSecurityPermissions].
extension RoomSecurityPermissionsReading on RoomSecurityPermissions {
  bool get canChangeAny =>
      canChangeJoinRule ||
      canChangeHistoryVisibility ||
      canEnableEncryption ||
      canChangeMainAddress;
}
