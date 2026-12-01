import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// What the invite page tells the user of an invitation, with [userId].
typedef InviteReport = ({String userId, bool sent});

/// The invitations to one room sent from its invite page: who is being
/// invited, and who was, so that nobody is invited twice from it.
class InviteUsersModel extends PageModel<InviteReport> {
  InviteUsersModel(this._hub, this.roomId);

  final AccountCommands _hub;
  final String roomId;
  final Set<String> _invited = {};

  /// The users being invited.
  late final PendingChanges<String> inviting = pendingChanges();

  bool isInvited(String userId) => _invited.contains(userId);

  Future<void> invite(String userId) async {
    if (isInvited(userId)) {
      return;
    }
    final outcome = await inviting.run(
      userId,
      () => _hub.inviteUserToRoom(roomId, userId),
    );
    if (outcome.wasDropped) {
      return;
    }
    if (outcome.error case final error?) {
      report((userId: userId, sent: false), error);
      return;
    }
    update(() => _invited.add(userId));
    report((userId: userId, sent: true));
  }
}
