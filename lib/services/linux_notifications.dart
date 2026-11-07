import 'dart:async';

import 'package:dbus/dbus.dart';
import 'package:meteor/services/linux_session_bus.dart';
import 'package:meteor/services/notification_avatar.dart';

/// Desktop notifications over `org.freedesktop.Notifications`, one per room,
/// each with a button to mark the room as read and, on a server declaring
/// `inline-reply`, a field to reply to it.
///
/// Speaks D-Bus itself rather than through flutter_local_notifications, whose
/// Linux side reports a missing session bus as an uncaught error of its signal
/// subscription, hangs on every call after that, and misses clicks on a server
/// that starts after the app.
///
/// Notifications are a convenience, so nothing here throws when they cannot
/// be shown. Without a session bus or a notification server each attempt is
/// simply dropped, and one that appears later is used from then on, see
/// [LinuxSessionBus].
///
/// The server's answers are never needed to move on. [close] and [closeAll]
/// take effect locally at once, so signing out or quitting does not wait for
/// a server that hangs or a bus that went away with a call on it, which the
/// dbus package would leave unanswered forever. Only a room's next
/// notification waits for its previous one, whose ID it replaces.
class LinuxNotifications {
  LinuxNotifications({DBusClient Function()? connect}) {
    _bus = LinuxSessionBus(
      probedName: _serverName,
      onConnected: _watchServer,
      onLost: _forgetConnection,
      connect: connect,
    );
  }

  static const _serverName = 'org.freedesktop.Notifications';
  static const _serverPath = '/org/freedesktop/Notifications';
  static const _appName = 'Meteor';

  /// Both the installed desktop file's name and the themed icon's.
  static const _appId = 'cc.lxy.meteor';
  static const _category = 'im.received';
  static const _openAction = 'default';
  static const _markReadAction = 'mark-read';
  static const _inlineReplyCapability = 'inline-reply';
  static const _inlineReplyAction = 'inline-reply';
  static const _closedByUser = 2;
  static const _serverDefaultTimeout = -1;

  late final LinuxSessionBus _bus;
  LinuxNotificationHandlers _handlers = const LinuxNotificationHandlers();

  /// The bus name of the running server, the only one whose signals count.
  String? _serverOwner;

  /// Advanced whenever the server changes: IDs are only unique per server, so
  /// a restarted one hands out the same IDs for other notifications.
  int _serverGeneration = 0;

  /// What the running server declared it can do, asked once per server.
  Future<Set<String>>? _capabilities;

  /// The server's ID of each room's visible notification. Lives only as long
  /// as the process: a notification left by an earlier run is not replaced.
  final Map<String, int> _idsByRoom = {};

  /// Each room's latest notification waiting for the connection, which nothing
  /// here waits for: it may never come up.
  final Map<String, _RoomNotification> _waitingByRoom = {};

  /// The `Notify` call each room is waiting on. A call taken out of here is
  /// disowned, so its answer can no longer become a room's notification.
  final Map<String, _NotifyCall> _callsByRoom = {};

  /// [handlers] receive what the user does with a notification.
  ///
  /// Connects ahead of the first notification. The returned future covers
  /// that attempt, which a peer that never answers keeps from ending, so the
  /// app must not wait for it to come up.
  Future<void> start(LinuxNotificationHandlers handlers) {
    _handlers = handlers;
    return _bus.open();
  }

  Future<void> _watchServer(DBusClient client) async {
    _bus
      ..listen(
        client.nameOwnerChanged.where((change) => change.name == _serverName),
        (change) {
          _serverOwner = change.newOwner;
          _forgetServer();
        },
      )
      ..listen(_serverSignals(client, 'ActionInvoked', 'us'), (signal) {
        final roomId = _roomOf(signal.values[0].asUint32());
        if (roomId == null) {
          return;
        }
        switch (signal.values[1].asString()) {
          case _openAction:
            _handlers.onOpened?.call(roomId);
          case _markReadAction:
            _handlers.onMarkedRead?.call(roomId);
        }
      })
      ..listen(_serverSignals(client, 'NotificationReplied', 'us'), (signal) {
        final roomId = _roomOf(signal.values[0].asUint32());
        if (roomId != null) {
          _handlers.onReplied?.call(roomId, signal.values[1].asString());
        }
      })
      ..listen(_serverSignals(client, 'NotificationClosed', 'uu'), (signal) {
        final closedId = signal.values[0].asUint32();
        final roomId = _roomOf(closedId);
        _idsByRoom.removeWhere((_, id) => id == closedId);
        if (roomId != null && signal.values[1].asUint32() == _closedByUser) {
          _handlers.onDismissed?.call(roomId);
        }
      });
    _serverOwner = await client.getNameOwner(_serverName);
    _sendWaiting();
  }

  void _sendWaiting() {
    final waiting = _waitingByRoom.entries.toList(growable: false);
    _waitingByRoom.clear();
    for (final MapEntry(key: roomId, value: notification) in waiting) {
      // Whatever got through in the meantime is newer.
      if (!_callsByRoom.containsKey(roomId)) {
        unawaited(_notify(notification));
      }
    }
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
    _forgetIds();
    _callsByRoom.clear();
  }

  /// A lost connection's calls end by themselves, and what is queued behind
  /// them still goes out on the next connection. What was waiting for this
  /// one would only be out of date by the time another comes up.
  void _forgetConnection() {
    _forgetIds();
    _waitingByRoom.clear();
  }

  void _forgetIds() {
    _serverGeneration++;
    _idsByRoom.clear();
    _capabilities = null;
  }

  /// A server that does not answer declares nothing. That is not remembered:
  /// most often none is running yet.
  Future<Set<String>> _capabilitiesOf(DBusClient client) {
    return _capabilities ??= () async {
      final reply = await _call(
        client,
        'GetCapabilities',
        const [],
        replySignature: DBusSignature('as'),
      );
      if (reply == null) {
        _capabilities = null;
        return const <String>{};
      }
      return reply.values.first.asStringArray().toSet();
    }();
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
  /// waits for its ID and only the latest of those waiting is shown, and so
  /// does one finding no connection, which goes out when one is made. A bus
  /// that has gone would leave that wait unanswered, so it is asked something
  /// as well, which is what reveals the loss and ends the call.
  /// Whether the room has a notification up or on its way to the server.
  bool shows(String roomId) =>
      _idsByRoom.containsKey(roomId) ||
      _callsByRoom.containsKey(roomId) ||
      _waitingByRoom.containsKey(roomId);

  Future<void> show({
    required String roomId,
    required String title,
    required String body,
    required LinuxNotificationLabels labels,
    PreparedNotificationAvatar? image,
    bool silently = false,
  }) async {
    final notification = _RoomNotification(
      roomId: roomId,
      title: title,
      body: body,
      labels: labels,
      image: image,
      silently: silently,
    );
    final call = _callsByRoom[roomId];
    if (call != null) {
      call.next = notification;
      await _bus.runIfConnected((client) => client.nameHasOwner(_serverName));
    } else {
      await _present(notification);
    }
  }

  Future<void> _present(_RoomNotification notification) async {
    if (_bus.isConnected) {
      await _notify(notification);
    } else {
      _waitingByRoom[notification.roomId] = notification;
      unawaited(_bus.open());
    }
  }

  Future<void> _notify(_RoomNotification notification) async {
    final roomId = notification.roomId;
    final call = _NotifyCall();
    _callsByRoom[roomId] = call;
    final reply = await _bus.run((client) async {
      // Reconnecting takes a while, and the room may be read by then.
      if (!identical(_callsByRoom[roomId], call)) {
        return null;
      }
      final capabilities = await _capabilitiesOf(client);
      if (!identical(_callsByRoom[roomId], call)) {
        return null;
      }
      final canReply = capabilities.contains(_inlineReplyCapability);
      final labels = notification.labels;
      // Worked out per attempt: a new connection means the old ID is void.
      call.serverGeneration = _serverGeneration;
      return _call(client, 'Notify', [
        const DBusString(_appName),
        DBusUint32(_idsByRoom[roomId] ?? 0),
        const DBusString(_appId),
        DBusString(notification.title),
        DBusString(notification.body),
        DBusArray.string([
          _openAction,
          labels.open,
          _markReadAction,
          labels.markRead,
          if (canReply) ...[_inlineReplyAction, labels.reply],
        ]),
        DBusDict.stringVariant({
          'desktop-entry': const DBusString(_appId),
          'category': const DBusString(_category),
          if (notification.silently) 'suppress-sound': const DBusBoolean(true),
          if (canReply) ...{
            'x-kde-reply-placeholder-text': DBusString(labels.replyPlaceholder),
            'x-kde-reply-submit-button-text': DBusString(labels.reply),
          },
          if (notification.image case final image?)
            'image-data': _imageData(image),
        }),
        const DBusInt32(_serverDefaultTimeout),
      ], replySignature: DBusSignature('u'));
    });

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
      await _present(next);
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
    _waitingByRoom.remove(roomId);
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
    _waitingByRoom.clear();
    _callsByRoom.clear();
    await Future.wait(ids.map(_closeNotification));
  }

  Future<void> _closeNotification(int id) => _bus.runIfConnected(
    (client) => _call(client, 'CloseNotification', [DBusUint32(id)]),
  );

  /// Null when the server did not take the call: most often none is running,
  /// and any other error reply loses this one notification just the same.
  Future<DBusMethodSuccessResponse?> _call(
    DBusClient client,
    String method,
    List<DBusValue> arguments, {
    DBusSignature? replySignature,
  }) async {
    final server = DBusRemoteObject(
      client,
      name: _serverName,
      path: DBusObjectPath(_serverPath),
    );
    try {
      return await server.callMethod(
        _serverName,
        method,
        arguments,
        replySignature: replySignature,
      );
    } on DBusMethodResponseException {
      return null;
    } on DBusReplySignatureException {
      return null;
    }
  }
}

/// What the user can do with a notification, each given the notification's
/// room.
class LinuxNotificationHandlers {
  const LinuxNotificationHandlers({
    this.onOpened,
    this.onMarkedRead,
    this.onReplied,
    this.onDismissed,
  });

  final void Function(String roomId)? onOpened;
  final void Function(String roomId)? onMarkedRead;
  final void Function(String roomId, String text)? onReplied;

  /// The user closed the notification without doing anything with it.
  final void Function(String roomId)? onDismissed;
}

/// The words on a notification's buttons.
class LinuxNotificationLabels {
  const LinuxNotificationLabels({
    required this.open,
    required this.markRead,
    required this.reply,
    required this.replyPlaceholder,
  });

  final String open;
  final String markRead;
  final String reply;
  final String replyPlaceholder;
}

/// What [LinuxNotifications.show] was asked to show.
class _RoomNotification {
  const _RoomNotification({
    required this.roomId,
    required this.title,
    required this.body,
    required this.labels,
    required this.image,
    required this.silently,
  });

  final String roomId;
  final String title;
  final String body;
  final LinuxNotificationLabels labels;
  final PreparedNotificationAvatar? image;
  final bool silently;
}

/// A `Notify` call on its way.
class _NotifyCall {
  /// The server the call last went to.
  int? serverGeneration;

  /// The latest notification of the room waiting for this call's ID.
  _RoomNotification? next;
}
