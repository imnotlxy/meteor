import 'package:meteor/models/json.dart';

/// A room action whose required power level the roles and permissions page
/// shows and edits. [changeOtherSettings] is every other kind of room state.
enum PowerLevelAction {
  sendMessages,
  invite,
  kick,
  ban,
  redactOthers,
  notifyRoom,
  pinMessages,
  changeName,
  changeTopic,
  changeAvatar,
  changeJoinRule,
  changeHistoryVisibility,
  enableEncryption,
  changePowerLevels,
  changeOtherSettings,
}

/// The three roles the page offers for a threshold, by the power level each
/// stands for.
enum PowerLevelRole {
  member(0),
  moderator(50),
  administrator(100);

  final int level;

  const PowerLevelRole(this.level);

  /// `null` for a custom level, which the page shows as it is.
  static PowerLevelRole? forLevel(int level) {
    for (final role in values) {
      if (role.level == level) return role;
    }
    return null;
  }
}

/// The level [action] needs, and whether the user may change it.
class PowerLevelThreshold {
  final PowerLevelAction action;
  final int level;

  /// The homeserver refuses to change a threshold above the user's own
  /// level, so such a threshold is read-only even for someone who may change
  /// the others.
  final bool canChange;

  const PowerLevelThreshold({
    required this.action,
    required this.level,
    this.canChange = false,
  });

  PowerLevelRole? get role => PowerLevelRole.forLevel(level);

  factory PowerLevelThreshold.fromJson(JsonMap json) {
    return PowerLevelThreshold(
      action: enumFromJson(PowerLevelAction.values, json.string('action')),
      level: json.integer('level'),
      canChange: json.boolean('canChange'),
    );
  }
}

/// The power level each room action needs, in the order the page lists
/// them, with the user's own level.
class RoomPowerLevelSettings {
  final List<PowerLevelThreshold> thresholds;

  /// `null` for the creators of a v12 room, who rank above every level.
  final int? ownLevel;

  /// Whether the user may change the room's power levels at all.
  final bool canChange;
  final int usersDefault;

  const RoomPowerLevelSettings({
    required this.thresholds,
    required this.ownLevel,
    this.canChange = false,
    this.usersDefault = 0,
  });

  /// Whether the user's level reaches [level], which bounds what they may
  /// set a threshold to.
  bool reaches(int level) {
    final ownLevel = this.ownLevel;
    return ownLevel == null || level <= ownLevel;
  }

  int levelOf(PowerLevelAction action) =>
      thresholds.firstWhere((threshold) => threshold.action == action).level;

  /// Decodes `RoomPowerLevelSettingsData` from
  /// `native/meteor-dto/src/power_levels.rs`.
  factory RoomPowerLevelSettings.fromJson(JsonMap json) {
    return RoomPowerLevelSettings(
      thresholds: json.list('thresholds', PowerLevelThreshold.fromJson),
      ownLevel: json.integerOrNull('ownLevel'),
      canChange: json.boolean('canChange'),
      usersDefault: json.integer('usersDefault'),
    );
  }
}
