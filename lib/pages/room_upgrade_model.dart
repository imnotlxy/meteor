import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// How an upgrade ended that leaves its dialog nothing more to show: with
/// the room that replaces the old one, or with `null` once the session
/// ended, which is already leaving for the login page.
typedef RoomUpgradeEnd = ({String? replacementRoomId});

/// The upgrade of a room to the version its server offers, tried as often
/// as the user asks while it fails.
class RoomUpgradeModel extends PageModel<RoomUpgradeEnd> {
  RoomUpgradeModel(this._hub, this.roomId);

  final AccountCommands _hub;
  final String roomId;
  bool _hasEnded = false;

  late final PendingChanges<String> _upgrading = pendingChanges();

  /// Also once it ended, while the dialog closes.
  bool get isUpgrading => _upgrading.isNotEmpty || _hasEnded;

  /// Why the last try failed.
  HubException? get failure => _failure;
  HubException? _failure;

  Future<void> upgrade() async {
    if (isUpgrading) {
      return;
    }
    _failure = null;
    final outcome = await _upgrading.run(
      roomId,
      () => _hub.upgradeRoom(roomId),
    );
    // The dialog of a session that ended closes, with no room to go to.
    if (outcome.wasDropped && !outcome.sessionEnded) {
      return;
    }
    if (outcome.error case final error?) {
      update(() => _failure = error);
      return;
    }
    update(() => _hasEnded = true);
    report((replacementRoomId: outcome.value));
  }
}
