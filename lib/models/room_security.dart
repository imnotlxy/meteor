import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/hub.dart';

/// Who may join a room. [other] is a rule this client cannot set or name.
enum RoomJoinRule { invite, knock, public, restricted, knockRestricted, other }

/// Who may read the messages sent before they joined.
enum RoomHistoryVisibility { worldReadable, shared, invited, joined }

/// A room's access, history, encryption and address settings, as shown on
/// the security and privacy page, together with which of them the current
/// user's power level allows changing.
class RoomSecuritySettings {
  final RoomJoinRule joinRule;

  /// The spaces whose members may join a restricted room without an invite.
  final List<String> allowedSpaceIds;

  /// Whether the room version allows letting space members in.
  final bool supportsRestricted;
  final RoomHistoryVisibility historyVisibility;

  /// `null` while it is not confirmed, as right after enabling encryption
  /// when sync is slow and the homeserver could not be asked.
  final bool? isEncrypted;

  /// `null` when the homeserver could not be asked.
  final bool? isPublishedInDirectory;
  final String? canonicalAlias;
  final List<String> altAliases;

  /// The addresses on the user's homeserver; `null` when they could not be
  /// loaded.
  final List<String>? localAliases;

  /// The server part of the addresses the user can add.
  final String aliasServerName;
  final List<SpaceChoice> joinedSpaces;
  final RoomSecurityPermissions permissions;

  const RoomSecuritySettings({
    required this.joinRule,
    this.allowedSpaceIds = const [],
    this.supportsRestricted = true,
    required this.historyVisibility,
    required this.isEncrypted,
    this.isPublishedInDirectory,
    this.canonicalAlias,
    this.altAliases = const [],
    this.localAliases,
    required this.aliasServerName,
    this.joinedSpaces = const [],
    required this.permissions,
  });

  /// Every address the room is known by: the main one first, then those on
  /// the user's homeserver and the alternatives other servers published.
  List<String> get addresses =>
      {?canonicalAlias, ...?localAliases, ...altAliases}.toList();

  /// Decodes `RoomSecuritySettingsData` from `native/meteor-dto/src/security.rs`.
  factory RoomSecuritySettings.fromJson(JsonMap json) {
    return RoomSecuritySettings(
      joinRule: enumFromJson(RoomJoinRule.values, json.string('joinRule')),
      allowedSpaceIds: json.stringList('allowedSpaceIds'),
      supportsRestricted: json.boolean('supportsRestricted'),
      historyVisibility: enumFromJson(
        RoomHistoryVisibility.values,
        json.string('historyVisibility'),
      ),
      isEncrypted: json['isEncrypted'] as bool?,
      isPublishedInDirectory: json['isPublishedInDirectory'] as bool?,
      canonicalAlias: json.stringOrNull('canonicalAlias'),
      altAliases: json.stringList('altAliases'),
      localAliases: switch (json['localAliases']) {
        final List<Object?> aliases => aliases.cast<String>(),
        _ => null,
      },
      aliasServerName: json.string('aliasServerName'),
      joinedSpaces: json.list('joinedSpaces', SpaceChoice.fromJson),
      permissions: RoomSecurityPermissions.fromJson(
        json['permissions'] as JsonMap,
      ),
    );
  }
}

/// A joined space a restricted room can let in.
class SpaceChoice {
  final String roomId;
  final String name;

  const SpaceChoice({required this.roomId, required this.name});

  factory SpaceChoice.fromJson(JsonMap json) =>
      SpaceChoice(roomId: json.string('roomId'), name: json.string('name'));
}

/// Which security settings the current user's power level allows changing.
class RoomSecurityPermissions {
  final bool canChangeJoinRule;
  final bool canChangeHistoryVisibility;
  final bool canEnableEncryption;

  /// Covers the main and alternative addresses and publishing in the
  /// directory, which homeservers gate on the same level. Adding and
  /// removing addresses is up to the homeserver.
  final bool canChangeMainAddress;

  static const none = RoomSecurityPermissions(
    canChangeJoinRule: false,
    canChangeHistoryVisibility: false,
    canEnableEncryption: false,
    canChangeMainAddress: false,
  );

  const RoomSecurityPermissions({
    required this.canChangeJoinRule,
    required this.canChangeHistoryVisibility,
    required this.canEnableEncryption,
    required this.canChangeMainAddress,
  });

  bool get canChangeAny =>
      canChangeJoinRule ||
      canChangeHistoryVisibility ||
      canEnableEncryption ||
      canChangeMainAddress;

  /// Decodes `RoomSecurityPermissionsData` from
  /// `native/meteor-dto/src/security.rs`.
  factory RoomSecurityPermissions.fromJson(JsonMap json) {
    return RoomSecurityPermissions(
      canChangeJoinRule: json.boolean('canChangeJoinRule'),
      canChangeHistoryVisibility: json.boolean('canChangeHistoryVisibility'),
      canEnableEncryption: json.boolean('canEnableEncryption'),
      canChangeMainAddress: json.boolean('canChangeMainAddress'),
    );
  }
}

/// The outcome of adding an address to a room.
class AddedRoomAlias {
  final String alias;

  /// `false` when the address already belongs to another room.
  final bool added;

  /// Why the address, though added, could not become the main address of a
  /// room that had none.
  final HubErrorCode? mainAddressError;

  const AddedRoomAlias({
    required this.alias,
    required this.added,
    this.mainAddressError,
  });

  /// Decodes `AddedRoomAliasData` from `native/meteor-dto/src/security.rs`.
  factory AddedRoomAlias.fromJson(JsonMap json) {
    final mainAddressError = json.stringOrNull('mainAddressError');
    return AddedRoomAlias(
      alias: json.string('alias'),
      added: json.boolean('added'),
      mainAddressError: mainAddressError == null
          ? null
          : HubErrorCode.fromWire(mainAddressError),
    );
  }
}
