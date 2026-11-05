import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:meteor/services/notification_avatar.dart';

/// Desktop notifications over `org.freedesktop.Notifications`, one per room.
///
/// Speaks D-Bus itself rather than through flutter_local_notifications, whose
/// Linux side reports a missing session bus as an uncaught error of its signal
/// subscription, hangs on every call after that, and misses clicks on a server
/// that starts after the app.
///
/// Notifications are a convenience, so nothing here throws when they cannot
/// be shown. Without a session bus they stay off for the whole run. Without a
/// notification server each attempt is simply dropped, and one that starts
/// later is used from then on.
///
/// The server's answers are never needed to move on. [close] and [closeAll]
/// take effect locally at once, so signing out or quitting does not wait for
/// a server that hangs or a bus that went away with a call on it, which the
/// dbus package would leave unanswered forever. Only a room's next
/// notification waits for its previous one, whose ID it replaces.
class LinuxNotifications {
  LinuxNotifications({DBusClient Function()? connect})
    : _connect = connect ?? DBusClient.session;

  static const _serverName = 'org.freedesktop.Notifications';
  static const _serverPath = '/org/freedesktop/Notifications';
  static const _appName = 'Meteor';

  /// Both the installed desktop file's name and the themed icon's.
  static const _appId = 'cc.lxy.meteor';
  static const _category = 'im.received';
  static const _openAction = 'default';
  static const _serverDefaultTimeout = -1;

  final DBusClient Function() _connect;
  DBusRemoteObject? _server;

  /// The bus name of the running server, the only one whose signals count.
  String? _serverOwner;

  /// Advanced whenever the server changes: IDs are only unique per server, so
  /// a restarted one hands out the same IDs for other notifications.
  int _serverGeneration = 0;

  /// The server's ID of each room's visible notification. Lives only as long
  /// as the process: a notification left by an earlier run is not replaced.
  final Map<String, int> _idsByRoom = {};

  /// The `Notify` call each room is waiting on. A call taken out of here is
  /// disowned, so its answer can no longer become a room's notification.
  final Map<String, _NotifyCall> _callsByRoom = {};

  /// Completes the calls left unanswered once the connection turns out to be
  /// gone, which the dbus client only reveals to the next call.
  final Completer<DBusMethodSuccessResponse?> _connectionLost = Completer();

  /// [onOpened] receives the room of a notification the user clicked.
  Future<void> start({required void Function(String roomId) onOpened}) async {
    try {
      final client = _connect();
      // A signal subscription connects in the background, where a failure
      // could not be caught, so the connection has to be made here first.
      // Flatpak's bus proxy lets this call through.
      await client.nameHasOwner(_serverName);
      _subscribe(client, onOpened);
      _serverOwner = await client.getNameOwner(_serverName);
      _server = DBusRemoteObject(
        client,
        name: _serverName,
        path: DBusObjectPath(_serverPath),
      );
    } on IOException {
      return;
    } on DBusMethodResponseException {
      return;
    } on FormatException {
      return;
    } on String {
      // How the dbus package reports an address it cannot connect to.
      return;
    }
  }

  void _subscribe(DBusClient client, void Function(String roomId) onOpened) {
    client.nameOwnerChanged
        .where((change) => change.name == _serverName)
        .listen((change) {
          _serverOwner = change.newOwner;
          _forgetServer();
        });
    _serverSignals(client, 'ActionInvoked', 'us').listen((signal) {
      final roomId = _roomOf(signal.values[0].asUint32());
      if (roomId != null && signal.values[1].asString() == _openAction) {
        onOpened(roomId);
      }
    });
    _serverSignals(client, 'NotificationClosed', 'uu').listen((signal) {
      final closedId = signal.values[0].asUint32();
      _idsByRoom.removeWhere((_, id) => id == closedId);
    });
  }

  /// Subscribes by interface and path, as the client only resolves a bus name
  /// for an owner present at subscription time, and compares the sender here
  /// instead.
  Stream<DBusSignal> _serverSignals(
    DBusClient client,
    String name,
    String signature,
  ) =>
      DBusSignalStream(
        client,
        interface: _serverName,
        path: DBusObjectPath(_serverPath),
        name: name,
      ).where(
        (signal) =>
            signal.sender == _serverOwner &&
            signal.signature == DBusSignature(signature),
      );

  void _forgetServer() {
    _serverGeneration++;
    _idsByRoom.clear();
    _callsByRoom.clear();
  }

  String? _roomOf(int id) {
    for (final MapEntry(key: roomId, value: roomNotificationId)
        in _idsByRoom.entries) {
      if (roomNotificationId == id) {
        return roomId;
      }
    }
    return null;
  }

  /// Shows a notification, in place of the room's previous one if that is
  /// still up. [image] is the picture of whoever the message is from.
  ///
  /// While the room's previous notification is still on its way, this one
  /// waits for its ID and only the latest of those waiting is shown.
  Future<void> show({
    required String roomId,
    required String title,
    required String body,
    required String openActionLabel,
    PreparedNotificationAvatar? image,
  }) async {
    final notification = _RoomNotification(
      roomId: roomId,
      title: title,
      body: body,
      openActionLabel: openActionLabel,
      image: image,
    );
    final call = _callsByRoom[roomId];
    if (call != null) {
      call.next = notification;
    } else {
      await _notify(notification);
    }
  }

  Future<void> _notify(_RoomNotification notification) async {
    final roomId = notification.roomId;
    final call = _NotifyCall(_serverGeneration);
    _callsByRoom[roomId] = call;
    final reply = await _call('Notify', [
      const DBusString(_appName),
      DBusUint32(_idsByRoom[roomId] ?? 0),
      const DBusString(_appId),
      DBusString(notification.title),
      DBusString(notification.body),
      DBusArray.string([_openAction, notification.openActionLabel]),
      DBusDict.stringVariant({
        'desktop-entry': const DBusString(_appId),
        'category': const DBusString(_category),
        if (notification.image case final image?)
          'image-data': _imageData(image),
      }),
      const DBusInt32(_serverDefaultTimeout),
    ], replySignature: DBusSignature('u'));

    if (!identical(_callsByRoom[roomId], call)) {
      // Cancelled while on its way, so it must not stay up, and above all not
      // answer clicks once another account is signed in. Of a server that has
      // since gone, the ID means nothing.
      if (reply != null && call.serverGeneration == _serverGeneration) {
        unawaited(_closeNotification(reply.values.first.asUint32()));
      }
      return;
    }
    _callsByRoom.remove(roomId);
    if (reply != null) {
      _idsByRoom[roomId] = reply.values.first.asUint32();
    }
    if (call.next case final next?) {
      await _notify(next);
    }
  }

  static DBusStruct _imageData(PreparedNotificationAvatar image) {
    const bitsPerSample = 8;
    const channels = 4;
    return DBusStruct([
      DBusInt32(image.width),
      DBusInt32(image.height),
      DBusInt32(image.width * channels),
      const DBusBoolean(true),
      const DBusInt32(bitsPerSample),
      const DBusInt32(channels),
      DBusArray.byte(image.rgbaBytes),
    ]);
  }

  /// Takes the room's notification away, at once as far as clicks and later
  /// notifications go. The returned future only covers telling the server.
  Future<void> close(String roomId) async {
    _callsByRoom.remove(roomId);
    final id = _idsByRoom.remove(roomId);
    if (id != null) {
      await _closeNotification(id);
    }
  }

  /// Like [close] for every room, for when the account changes: clicks on
  /// what is still up must not reach the next account.
  Future<void> closeAll() async {
    final ids = _idsByRoom.values.toList(growable: false);
    _idsByRoom.clear();
    _callsByRoom.clear();
    await Future.wait(ids.map(_closeNotification));
  }

  Future<void> _closeNotification(int id) =>
      _call('CloseNotification', [DBusUint32(id)]);

  /// Null when the call did not go through: most often no server is running,
  /// and any other error reply loses this one notification just the same.
  Future<DBusMethodSuccessResponse?> _call(
    String method,
    List<DBusValue> arguments, {
    DBusSignature? replySignature,
  }) async {
    final server = _server;
    if (server == null) {
      return null;
    }
    try {
      return await Future.any([
        server.callMethod(
          _serverName,
          method,
          arguments,
          replySignature: replySignature,
        ),
        _connectionLost.future,
      ]);
    } on DBusMethodResponseException {
      return null;
    } on DBusReplySignatureException {
      return null;
    } on DBusClosedException {
      _loseConnection();
      return null;
    } on IOException {
      _loseConnection();
      return null;
    }
  }

  void _loseConnection() {
    _server = null;
    _forgetServer();
    if (!_connectionLost.isCompleted) {
      _connectionLost.complete(null);
    }
  }
}

/// What [LinuxNotifications.show] was asked to show.
class _RoomNotification {
  const _RoomNotification({
    required this.roomId,
    required this.title,
    required this.body,
    required this.openActionLabel,
    required this.image,
  });

  final String roomId;
  final String title;
  final String body;
  final String openActionLabel;
  final PreparedNotificationAvatar? image;
}

/// A `Notify` call on its way.
class _NotifyCall {
  _NotifyCall(this.serverGeneration);

  final int serverGeneration;

  /// The latest notification of the room waiting for this call's ID.
  _RoomNotification? next;
}
