import 'dart:async';

import 'package:meteor/models/room_security.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// The settings of the security page, each kind saved on its own.
enum RoomSecurityGroup { access, history, encryption, directory, addresses }

/// A change that could not be made, or was made only in part: what was
/// being done, in the page's words, and why.
typedef RoomSecurityFailure = ({String action, HubErrorCode? code});

/// A room's access, history, encryption and address settings, and the
/// changes to them.
///
/// The settings are read again whenever sync changes the room and after
/// each change; only the latest read may show, and one that failed keeps
/// the settings the page has. A change shows the requested value while it
/// is saved, takes no other change of its group meanwhile, and keeps why it
/// failed under the group until the next change of it.
class RoomSecurityModel extends PageModel<Never> {
  RoomSecurityModel(this._hub, AccountEventStreams events, this.roomId) {
    follow(
      events.roomDetailsChanged.where((changed) => changed == roomId),
      (_) => unawaited(settings.load()),
    );
    unawaited(settings.load());
  }

  final AccountCommands _hub;
  final String roomId;
  final Map<RoomSecurityGroup, RoomSecurityFailure> _failures = {};

  late final Loaded<RoomSecuritySettings> settings = loaded(
    () => _hub.roomSecuritySettings(roomId),
  );

  late final PendingChanges<RoomSecurityGroup> saving = pendingChanges();

  /// What was asked for while it is being saved.
  RoomJoinRule? get pendingJoinRule => _pendingJoinRule;
  RoomJoinRule? _pendingJoinRule;

  RoomHistoryVisibility? get pendingHistoryVisibility =>
      _pendingHistoryVisibility;
  RoomHistoryVisibility? _pendingHistoryVisibility;

  bool? get pendingPublished => _pendingPublished;
  bool? _pendingPublished;

  RoomSecurityFailure? failureOf(RoomSecurityGroup group) => _failures[group];

  Future<void> changeJoinRule(
    RoomJoinRule rule, {
    required List<String> allowedSpaceIds,
    required String failedAction,
  }) async {
    if (saving.contains(RoomSecurityGroup.access)) {
      return;
    }
    _pendingJoinRule = rule;
    await _apply(
      RoomSecurityGroup.access,
      failedAction,
      () =>
          _hub.setRoomJoinRule(roomId, rule, allowedSpaceIds: allowedSpaceIds),
    );
    update(() => _pendingJoinRule = null);
  }

  Future<void> changeHistoryVisibility(
    RoomHistoryVisibility visibility, {
    required String failedAction,
  }) async {
    if (saving.contains(RoomSecurityGroup.history)) {
      return;
    }
    _pendingHistoryVisibility = visibility;
    await _apply(
      RoomSecurityGroup.history,
      failedAction,
      () => _hub.setRoomHistoryVisibility(roomId, visibility),
    );
    update(() => _pendingHistoryVisibility = null);
  }

  Future<void> enableEncryption({required String failedAction}) => _apply(
    RoomSecurityGroup.encryption,
    failedAction,
    () => _hub.enableRoomEncryption(roomId),
  );

  Future<void> setPublished(
    bool published, {
    required String failedAction,
  }) async {
    if (saving.contains(RoomSecurityGroup.directory)) {
      return;
    }
    _pendingPublished = published;
    await _apply(
      RoomSecurityGroup.directory,
      failedAction,
      () => _hub.setRoomDirectoryVisibility(roomId, published: published),
    );
    update(() => _pendingPublished = null);
  }

  /// Takes in an address that was added elsewhere. One that could not
  /// become the main address, for [mainAddressError], is still listed, with
  /// [notMainAction] to say so.
  void addressAdded({
    required String notMainAction,
    required HubErrorCode? mainAddressError,
  }) {
    update(() {
      _failures.remove(RoomSecurityGroup.addresses);
      if (mainAddressError != null &&
          mainAddressError != HubErrorCode.sessionEnded) {
        _failures[RoomSecurityGroup.addresses] = (
          action: notMainAction,
          code: mainAddressError,
        );
      }
    });
    unawaited(settings.load());
  }

  Future<void> makeMainAddress(String alias, {required String failedAction}) =>
      _apply(
        RoomSecurityGroup.addresses,
        failedAction,
        () => _hub.setRoomCanonicalAlias(roomId, alias),
      );

  Future<void> removeAddress(String alias, {required String failedAction}) =>
      _apply(
        RoomSecurityGroup.addresses,
        failedAction,
        () => _hub.removeRoomAlias(roomId, alias),
      );

  /// Runs [change] for [group], reading the settings anew after it succeeds
  /// and keeping under the group why it failed. The group is saving until
  /// that read is in.
  Future<void> _apply(
    RoomSecurityGroup group,
    String failedAction,
    Future<void> Function() change,
  ) async {
    _failures.remove(group);
    final outcome = await saving.run(group, () async {
      await change();
      await settings.load();
    });
    if (outcome.error case final error?) {
      update(() => _failures[group] = (action: failedAction, code: error.code));
    }
  }
}
