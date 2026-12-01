import 'dart:async';

import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_power_levels.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// A change that failed: what was being done, in the page's words, and why.
typedef RoleChangeFailure = ({String action, HubException error});

typedef _Read = ({
  RoomPowerLevelSettings? settings,
  HubException? settingsError,
  RoomMembers? members,
  HubException? membersError,
});

/// A room's power level settings and members, and the changes to them.
///
/// The two are read together whenever sync changes the room and after each
/// change, and only the latest read may show, or an older one could replace
/// a newer. A read that failed keeps what the page has: each half goes on
/// with its last value next to its failure. A change shows the requested
/// value while it is saved, and keeps why it failed under its group [G],
/// which the page chooses, until the next change of that group.
class RoomRolesModel<G> extends PageModel<Never> {
  RoomRolesModel(this._hub, AccountEventStreams events, this.roomId) {
    follow(
      events.roomDetailsChanged.where((changed) => changed == roomId),
      (_) => unawaited(load()),
    );
    unawaited(load());
  }

  final AccountCommands _hub;
  final String roomId;
  final Map<G, RoleChangeFailure> _failures = {};
  final Map<PowerLevelAction, int> _pendingLevels = {};

  late final Loaded<_Read> _read = loaded(() async {
    final settings = _attempt(() => _hub.roomPowerLevelSettings(roomId));
    final members = _attempt(() => _hub.roomMembers(roomId));
    final (settingsRead, settingsError) = await settings;
    final (membersRead, membersError) = await members;
    // Not a read that failed in part: nobody takes this answer.
    for (final error in [settingsError, membersError]) {
      if (error != null && error.isSessionEnd) {
        throw error;
      }
    }
    return (
      settings: settingsRead,
      settingsError: settingsError,
      members: membersRead,
      membersError: membersError,
    );
  });

  late final PendingChanges<PowerLevelAction> _savingLevels = pendingChanges();

  /// The members whose role is being changed, by user ID.
  late final PendingChanges<String> savingMembers = pendingChanges();

  RoomPowerLevelSettings? get settings => _settings;
  RoomPowerLevelSettings? _settings;

  RoomMembers? get members => _members;
  RoomMembers? _members;

  /// Why the latest read of the settings failed.
  HubException? get loadError => _read.value?.settingsError;

  /// Why the latest read of the members failed.
  HubException? get membersError => _read.value?.membersError;

  bool get isLoading => _read.isLoading;

  /// The level asked for [action] while it is being saved.
  int? pendingLevelOf(PowerLevelAction action) => _pendingLevels[action];

  RoleChangeFailure? failureOf(G group) => _failures[group];

  Future<void> load() async {
    if (!await _read.load()) {
      return;
    }
    final read = _read.value!;
    update(() {
      _settings = read.settings ?? _settings;
      _members = read.members ?? _members;
    });
  }

  Future<void> setThreshold(
    G group,
    String failedAction,
    PowerLevelAction action,
    int level,
  ) async {
    if (_savingLevels.contains(action)) {
      return;
    }
    _pendingLevels[action] = level;
    await _savingLevels.run(
      action,
      () => _apply(
        group,
        failedAction,
        () => _hub.setRoomPowerLevelThreshold(roomId, action, level),
      ),
    );
    update(() => _pendingLevels.remove(action));
  }

  Future<void> setMemberLevel(
    G group,
    String failedAction,
    String userId,
    int level,
  ) => savingMembers.run(
    userId,
    () => _apply(
      group,
      failedAction,
      () => _hub.setRoomMemberPowerLevel(roomId, userId, level),
    ),
  );

  /// Runs [change], reading anew after it succeeds and keeping under
  /// [group] why it failed. The end of the session needs no explaining.
  Future<void> _apply(
    G group,
    String failedAction,
    Future<void> Function() change,
  ) async {
    update(() => _failures.remove(group));
    final (_, error) = await _attempt(() async {
      await change();
      return true;
    });
    if (isDisposed) {
      return;
    }
    if (error == null) {
      await load();
    } else if (!error.isSessionEnd) {
      update(() => _failures[group] = (action: failedAction, error: error));
    }
  }
}

Future<(T?, HubException?)> _attempt<T>(Future<T> Function() command) async {
  try {
    return (await command(), null);
  } on HubException catch (error) {
    return (null, error);
  }
}
