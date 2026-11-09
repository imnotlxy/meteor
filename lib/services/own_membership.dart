import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/services/native/hub.dart';

/// The user's own membership of one room: what the hub knows when this is
/// created, kept current by its changes, so that a page opened after the
/// membership changed shows the same as one that saw it change. `null` until
/// the hub answered, or when it could not.
///
/// Follows the account in front, or [account] across switches.
class OwnMembershipNotifier extends ValueNotifier<SpaceRoomMembership?> {
  final String roomId;
  final AccountHub? account;
  late final StreamSubscription<OwnMembershipChange> _changes;
  bool _changedSinceAsked = false;
  bool _isDisposed = false;

  OwnMembershipNotifier(this.roomId, {this.account}) : super(null) {
    // Listening first, so no change between asking and the answer is lost;
    // a change seen before the answer is at least as recent as the answer.
    final changes =
        account?.events.ownMembershipChanged ?? HubEvents.ownMembershipChanged;
    _changes = changes.listen((change) {
      if (change.roomId == roomId) {
        _changedSinceAsked = true;
        value = change.membership;
      }
    });
    unawaited(_ask());
  }

  Future<void> _ask() async {
    final OwnMembershipChange current;
    try {
      current = await (account ?? Hub).ownMembership(roomId);
    } on HubException {
      return;
    }
    if (!_changedSinceAsked && !_isDisposed) {
      value = current.membership;
    }
  }

  /// Nothing can be sent or left once the user is no longer in the room; an
  /// unknown room or a membership not known yet allows both as before.
  bool get allowsTakingPart => switch (value) {
    null || SpaceRoomMembership.joined || SpaceRoomMembership.none => true,
    SpaceRoomMembership.invited ||
    SpaceRoomMembership.knocked ||
    SpaceRoomMembership.left ||
    SpaceRoomMembership.banned => false,
  };

  @override
  void dispose() {
    _isDisposed = true;
    unawaited(_changes.cancel());
    super.dispose();
  }
}
