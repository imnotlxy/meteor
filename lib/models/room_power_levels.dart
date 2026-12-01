import 'package:meteor/models/generated/power_levels.g.dart';

export 'package:meteor/models/generated/power_levels.g.dart'
    show PowerLevelAction, PowerLevelThreshold, RoomPowerLevelSettings;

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

/// What the user interface asks of a [PowerLevelThreshold].
extension PowerLevelThresholdReading on PowerLevelThreshold {
  PowerLevelRole? get role => PowerLevelRole.forLevel(level);
}

/// What the user interface asks of a [RoomPowerLevelSettings].
extension RoomPowerLevelSettingsReading on RoomPowerLevelSettings {
  /// Whether the user's level reaches [level], which bounds what they may
  /// set a threshold to.
  bool reaches(int level) {
    final ownLevel = this.ownLevel;
    return ownLevel == null || level <= ownLevel;
  }

  int levelOf(PowerLevelAction action) =>
      thresholds.firstWhere((threshold) => threshold.action == action).level;
}
