/// Opens the room of a tapped notification, whichever way the tap arrived:
/// a local notification from [NotificationCoordinator] or a push shown by the
/// platform push SDK through [PushManager].
///
/// A tap that arrives while the session present at launch is still being
/// restored is held until that session is authenticated. Once the launch
/// session is gone (it failed to restore or signed out), held and later
/// unauthenticated taps are dropped, so a notification is never opened in an
/// account it does not belong to.
class NotificationTapRouter {
  void Function(String roomId)? onOpenRoom;

  bool _authenticated = false;
  bool _launchSessionCurrent = true;
  String? _heldRoomId;

  void open(String roomId) {
    if (_authenticated) {
      onOpenRoom?.call(roomId);
    } else if (_launchSessionCurrent) {
      _heldRoomId = roomId;
    }
  }

  /// Opens the tap that launched the app. Reading it from the platform can
  /// take long enough for the launch session to end and another account to
  /// sign in, so it is dropped unless the launch session is still current.
  void openLaunchTap(String roomId) {
    if (_launchSessionCurrent) {
      open(roomId);
    }
  }

  void setAuthenticated(bool authenticated) {
    _authenticated = authenticated;
    if (!authenticated) {
      _launchSessionCurrent = false;
      _heldRoomId = null;
      return;
    }
    final roomId = _heldRoomId;
    _heldRoomId = null;
    if (roomId != null) {
      onOpenRoom?.call(roomId);
    }
  }
}
