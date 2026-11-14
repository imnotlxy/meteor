import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:dbus/dbus.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/linux_session_bus.dart';
import 'package:meteor/services/notification_avatar.dart';
import 'package:meteor/services/notification_record.dart';

/// Desktop notifications over `org.freedesktop.Notifications`, one per room,
/// each with a button to mark the room as read and, on a server declaring
/// `inline-reply`, a field to reply to it; and one per ringing call, with
/// buttons to answer and decline it.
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
///
/// The notifications of calls, which never expire, are written down in
/// [callRecord] while they are up, by their server and ID, and those an
/// earlier run left are taken back on connecting to the same server.
class LinuxNotifications implements CallNotifications {
  LinuxNotifications({
    DBusClient Function()? connect,
    NotificationRecord? callRecord,
  }) : _leftovers = LeftoverNotifications(callRecord) {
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
  static const _callCategory = 'call.incoming';
  static const _openAction = 'default';
  static const _markReadAction = 'mark-read';
  static const _answerAction = 'call-accept';
  static const _declineAction = 'call-decline';
  static const _criticalUrgency = 2;
  static const _neverExpires = 0;
  static const _inlineReplyCapability = 'inline-reply';
  static const _inlineReplyAction = 'inline-reply';
  static const _closedByUser = 2;
  static const _serverDefaultTimeout = -1;

  late final LinuxSessionBus _bus;
  final LeftoverNotifications _leftovers;
  LinuxNotificationHandlers _handlers = const LinuxNotificationHandlers();

  @override
  CallNotificationHandlers? get callHandlers => _callHandlers;

  @override
  set callHandlers(CallNotificationHandlers? handlers) {
    _callHandlers = handlers;
    if (handlers == null) return;
    final unhandled = _unhandledPresses.toList();
    _unhandledPresses.clear();
    for (final press in unhandled) {
      press(handlers);
    }
  }

  CallNotificationHandlers? _callHandlers;

  /// The presses on calls' buttons while nobody handled them, as in the
  /// switch of accounts, whose next account's handlers take them.
  final List<void Function(CallNotificationHandlers handlers)>
  _unhandledPresses = [];

  /// The calls whose notifications the server shows, by their IDs. One the
  /// app took back stays until the server tells it closed, as a press may
  /// have come before the server heard of it.
  final Map<int, NotifiedCall> _shownCalls = {};

  /// The bus name of the running server, the only one whose signals count.
  String? _serverOwner;

  /// Advanced whenever the server changes: IDs are only unique per server, so
  /// a restarted one hands out the same IDs for other notifications.
  int _serverGeneration = 0;

  /// What the running server declared it can do, asked once per server.
  Future<Set<String>>? _capabilities;

  /// The server's ID of each room's or call's visible notification. Lives
  /// only as long as the isolate: a room's notification left by an earlier
  /// run is not replaced, and a call's is taken back, see [_closeLeftovers].
  final Map<_Key, int> _ids = {};

  /// The server each call's notification is up on, as [_serverOf] names it.
  final Map<_Key, String> _callServers = {};

  /// The ID of the bus the connection is to, asked once per connection.
  Future<String>? _busId;

  /// Each latest notification waiting for the connection, which nothing here
  /// waits for: it may never come up.
  final Map<_Key, _Notification> _waiting = {};

  /// The `Notify` call each notification is waiting on. A call taken out of
  /// here is disowned, so its answer can no longer become a notification.
  final Map<_Key, _NotifyCall> _calls = {};

  /// The activation token the server handed along with the user's last click
  /// on a notification, until the click itself arrives.
  final Map<int, String> _activationTokens = {};

  /// The `Notify` calls sent whose answer has not been taken in yet. A
  /// server may never answer, and the dbus client waits for as long as the
  /// connection lasts, so the account changing and the server or the
  /// connection going end the wait here.
  final Set<_NotifyCall> _answersDue = {};

  /// Presses on notifications whose `Notify` answer is not taken in yet: the
  /// server shows a notification as it answers, and a busy app may take in
  /// a press before that answer. They are kept until the answers due are in.
  final Map<int, ({String action, String? token})> _earlyActions = {};

  /// Like [_earlyActions] for the server telling a notification closed, as
  /// it does right after a press, by the reason it gives. Taken in after the
  /// answer, it would leave the notification's ID as if it were still up.
  final Map<int, int> _earlyCloses = {};

  @visibleForTesting
  int get earlyActionCount => _earlyActions.length;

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
      ..listen(_serverSignals(client, 'ActivationToken', 'us'), (signal) {
        _activationTokens[signal.values[0].asUint32()] = signal.values[1]
            .asString();
      })
      ..listen(_serverSignals(client, 'ActionInvoked', 'us'), (signal) {
        final id = signal.values[0].asUint32();
        _act(id, signal.values[1].asString(), _activationTokens.remove(id));
      })
      ..listen(_serverSignals(client, 'NotificationReplied', 'us'), (signal) {
        if (_keyOf(signal.values[0].asUint32()) case (
          kind: _Kind.room,
          :final id,
        )) {
          _handlers.onReplied?.call(id, signal.values[1].asString());
        }
      })
      ..listen(_serverSignals(client, 'NotificationClosed', 'uu'), (signal) {
        _closed(signal.values[0].asUint32(), signal.values[1].asUint32());
      });
    _serverOwner = await client.getNameOwner(_serverName);
    _sendWaiting();
    unawaited(_bus.runIfConnected(_closeLeftovers));
  }

  void _act(int id, String action, String? token) {
    if (_keyOf(id) case (kind: _Kind.room, :final id)) {
      switch (action) {
        case _openAction:
          _handlers.onOpened?.call(id);
        case _markReadAction:
          _handlers.onMarkedRead?.call(id);
      }
    } else if (_shownCalls[id] case final call?) {
      _pressCall(call, action, token);
    } else if (_answersDue.isNotEmpty && !_earlyCloses.containsKey(id)) {
      _earlyActions[id] = (action: action, token: token);
    }
  }

  void _closed(int closedId, int reason) {
    final key = _keyOf(closedId);
    if (key == null &&
        !_shownCalls.containsKey(closedId) &&
        _answersDue.isNotEmpty) {
      _earlyCloses[closedId] = reason;
      return;
    }
    _ids.removeWhere((_, id) => id == closedId);
    _shownCalls.remove(closedId);
    _activationTokens.remove(closedId);
    if (key?.kind == _Kind.call) _saveCalls();
    if (key case (kind: _Kind.room, :final id) when reason == _closedByUser) {
      _handlers.onDismissed?.call(id);
    }
  }

  /// Takes [call]'s answer, the notification [id], as in: a press on it
  /// that came first acts now, a close that came first closes it, and what
  /// is left once no answer is due was about none of these.
  void _answerTakenIn(_NotifyCall call, int? id) {
    _answersDue.remove(call);
    if (id != null) {
      if (_earlyActions.remove(id) case (:final action, :final token)) {
        _act(id, action, token);
      }
      if (_earlyCloses.remove(id) case final reason?) _closed(id, reason);
    }
    if (_answersDue.isEmpty) {
      _earlyActions.clear();
      _earlyCloses.clear();
    }
  }

  void _pressCall(NotifiedCall call, String action, String? token) {
    void press(CallNotificationHandlers handlers) {
      switch (action) {
        case _openAction:
          handlers.onOpened(call, token);
        case _answerAction:
          handlers.onAnswered(call, token);
        case _declineAction:
          handlers.onDeclined(call);
      }
    }

    if (_callHandlers case final handlers?) {
      press(handlers);
    } else {
      _unhandledPresses.add(press);
    }
  }

  /// Takes back the notifications of calls an earlier run left up on the
  /// server running now. Those on another are gone with it, and an ID of
  /// theirs may now be another app's notification.
  Future<void> _closeLeftovers(DBusClient client) async {
    final leftovers = await _leftovers.take();
    final server = leftovers.isEmpty ? null : await _serverOf(client);
    for (final entry in leftovers) {
      final separator = entry.lastIndexOf(' ');
      final id = int.tryParse(entry.substring(separator + 1));
      if (id != null && server != null && entry.startsWith('$server ')) {
        unawaited(_closeNotification(id));
      }
    }
    _saveCalls();
  }

  /// Names the running server so that no other bus or server shares the
  /// name: the bus's own ID and the server's unique name on it. Null when
  /// none is running.
  Future<String?> _serverOf(DBusClient client) async {
    try {
      final busId = await (_busId ??= client.getId());
      final owner = await client.getNameOwner(_serverName);
      return owner == null ? null : '$busId $owner';
    } on DBusMethodResponseException {
      return null;
    }
  }

  void _saveCalls() {
    _callServers.removeWhere((key, _) => !_ids.containsKey(key));
    unawaited(
      _leftovers.save([
        for (final MapEntry(:key, value: server) in _callServers.entries)
          '$server ${_ids[key]}',
      ]),
    );
  }

  void _sendWaiting() {
    final waiting = _waiting.entries.toList(growable: false);
    _waiting.clear();
    for (final MapEntry(:key, value: notification) in waiting) {
      // Whatever got through in the meantime is newer.
      if (!_calls.containsKey(key)) {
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
    _calls.clear();
  }

  /// A lost connection's calls end by themselves, and what is queued behind
  /// them still goes out on the next connection. What was waiting for this
  /// one would only be out of date by the time another comes up.
  void _forgetConnection() {
    _forgetIds();
    _waiting.clear();
    _busId = null;
  }

  void _forgetIds() {
    _serverGeneration++;
    _ids.clear();
    _shownCalls.clear();
    _activationTokens.clear();
    _answersDue.clear();
    _earlyActions.clear();
    _earlyCloses.clear();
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

  _Key? _keyOf(int id) {
    for (final MapEntry(:key, value: notificationId) in _ids.entries) {
      if (notificationId == id) {
        return key;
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
  bool shows(String roomId) {
    final key = _roomKey(roomId);
    return _ids.containsKey(key) ||
        _calls.containsKey(key) ||
        _waiting.containsKey(key);
  }

  Future<void> show({
    required String roomId,
    required String title,
    required String body,
    required LinuxNotificationLabels labels,
    PreparedNotificationAvatar? image,
    bool silently = false,
  }) async {
    await _show(
      _Notification(
        key: _roomKey(roomId),
        title: title,
        body: body,
        roomLabels: labels,
        image: image,
        silently: silently,
      ),
    );
  }

  @override
  bool get ringsForCalls => false;

  @override
  Future<bool> showCall({
    required NotifiedCall call,
    required String title,
    required String body,
    required CallNotificationLabels labels,
    required bool ringsHere,
  }) async {
    await _show(
      _Notification(
        key: _callKey(call.callId),
        call: call,
        title: title,
        body: body,
        callLabels: labels,
        silently: ringsHere,
      ),
    );
    // The notification server answers later, if at all; nothing waits on it
    // here, as these notifications do not ring.
    return true;
  }

  Future<void> _show(_Notification notification) async {
    final call = _calls[notification.key];
    if (call != null) {
      call.next = notification;
      await _bus.runIfConnected((client) => client.nameHasOwner(_serverName));
    } else {
      await _present(notification);
    }
  }

  Future<void> _present(_Notification notification) async {
    if (_bus.isConnected) {
      await _notify(notification);
    } else {
      _waiting[notification.key] = notification;
      unawaited(_bus.open());
    }
  }

  Future<void> _notify(_Notification notification) async {
    final key = notification.key;
    final call = _NotifyCall();
    _calls[key] = call;
    final ({int id, String? server})? reply;
    try {
      reply = await _bus.run<({int id, String? server})?>((client) async {
        // Reconnecting takes a while, and the room may be read by then.
        if (!identical(_calls[key], call)) {
          return null;
        }
        final capabilities = await _capabilitiesOf(client);
        if (!identical(_calls[key], call)) {
          return null;
        }
        // Worked out per attempt: a new connection means the old ID is void.
        call.serverGeneration = _serverGeneration;
        final isCall = notification.callLabels != null;
        _answersDue.add(call);
        final reply = await _call(client, 'Notify', [
          const DBusString(_appName),
          DBusUint32(_ids[key] ?? 0),
          const DBusString(_appId),
          DBusString(notification.title),
          DBusString(notification.body),
          DBusArray.string(_actionsOf(notification, capabilities)),
          DBusDict.stringVariant(_hintsOf(notification, capabilities)),
          // A call rings until it stops, which the app tells the server of.
          DBusInt32(isCall ? _neverExpires : _serverDefaultTimeout),
        ], replySignature: DBusSignature('u'));
        if (reply == null) return null;
        // The server that answered, unless it has just gone, in which case
        // the ID is forgotten with it.
        final server = isCall ? await _serverOf(client) : null;
        return (id: reply.values.first.asUint32(), server: server);
      });
    } on Object {
      _answerTakenIn(call, null);
      rethrow;
    }

    if (!identical(_calls[key], call)) {
      // Cancelled while on its way, so it must not stay up, and above all not
      // answer clicks once another account is signed in. Of a server that has
      // since gone, the ID means nothing. A call's buttons name its account,
      // so they still act until the server tells it closed, as those of one
      // taken back after it arrived do.
      if (reply != null && call.serverGeneration == _serverGeneration) {
        if (notification.call case final shownCall?) {
          _shownCalls[reply.id] = shownCall;
        }
        unawaited(_closeNotification(reply.id));
        _answerTakenIn(call, reply.id);
      } else {
        _answerTakenIn(call, null);
      }
      return;
    }
    _calls.remove(key);
    if (reply != null) {
      _ids[key] = reply.id;
      if (notification.call case final shownCall?) {
        _shownCalls[reply.id] = shownCall;
      }
      if (reply.server case final server?) {
        _callServers[key] = server;
        _saveCalls();
      }
    }
    _answerTakenIn(call, reply?.id);
    if (call.next case final next?) {
      await _present(next);
    }
  }

  static List<String> _actionsOf(
    _Notification notification,
    Set<String> capabilities,
  ) {
    if (notification.callLabels case final labels?) {
      // Labels on every button, as a server may show the default one too.
      return [
        _openAction,
        labels.open,
        _declineAction,
        labels.decline,
        _answerAction,
        labels.answer,
      ];
    }
    final labels = notification.roomLabels!;
    return [
      _openAction,
      labels.open,
      _markReadAction,
      labels.markRead,
      if (capabilities.contains(_inlineReplyCapability)) ...[
        _inlineReplyAction,
        labels.reply,
      ],
    ];
  }

  static Map<String, DBusValue> _hintsOf(
    _Notification notification,
    Set<String> capabilities,
  ) {
    final isCall = notification.callLabels != null;
    final labels = notification.roomLabels;
    final canReply =
        labels != null && capabilities.contains(_inlineReplyCapability);
    return {
      'desktop-entry': const DBusString(_appId),
      'category': DBusString(isCall ? _callCategory : _category),
      // Critical ones stay until closed, rather than leaving for the tray.
      if (isCall) 'urgency': const DBusByte(_criticalUrgency),
      if (notification.silently) 'suppress-sound': const DBusBoolean(true),
      if (canReply) ...{
        'x-kde-reply-placeholder-text': DBusString(labels.replyPlaceholder),
        'x-kde-reply-submit-button-text': DBusString(labels.reply),
      },
      if (notification.image case final image?) 'image-data': _imageData(image),
    };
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
  Future<void> close(String roomId) => _close(_roomKey(roomId));

  @override
  Future<void> closeCall(String callId) => _close(_callKey(callId));

  Future<void> _close(_Key key) async {
    _waiting.remove(key);
    _calls.remove(key);
    final id = _ids.remove(key);
    if (key.kind == _Kind.call) _saveCalls();
    if (id != null) {
      await _closeNotification(id);
    }
  }

  /// Like [close] for every room and call, for when the account changes:
  /// clicks on a room's notification still up must not reach the next
  /// account. Those on a call's name the call's account.
  Future<void> closeAll() async {
    final ids = _ids.values.toList(growable: false);
    _ids.clear();
    _waiting.clear();
    _calls.clear();
    _answersDue.clear();
    _earlyActions.clear();
    _earlyCloses.clear();
    _saveCalls();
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

enum _Kind { room, call }

/// Rooms and calls each have a notification of their own.
typedef _Key = ({_Kind kind, String id});

_Key _roomKey(String roomId) => (kind: _Kind.room, id: roomId);

_Key _callKey(String callId) => (kind: _Kind.call, id: callId);

/// What [LinuxNotifications] was asked to show: a room's, with
/// [roomLabels], or a [call]'s, with [callLabels].
class _Notification {
  const _Notification({
    required this.key,
    this.call,
    required this.title,
    required this.body,
    this.roomLabels,
    this.callLabels,
    this.image,
    required this.silently,
  });

  final _Key key;
  final NotifiedCall? call;
  final String title;
  final String body;
  final LinuxNotificationLabels? roomLabels;
  final CallNotificationLabels? callLabels;
  final PreparedNotificationAvatar? image;
  final bool silently;
}

/// A `Notify` call on its way.
class _NotifyCall {
  /// The server the call last went to.
  int? serverGeneration;

  /// The latest notification waiting for this call's ID.
  _Notification? next;
}
