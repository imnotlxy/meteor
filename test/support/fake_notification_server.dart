import 'dart:async';

import 'package:dbus/dbus.dart';

/// One `Notify` call as the notification server received it.
class ReceivedNotification {
  ReceivedNotification(this.id, List<DBusValue> arguments)
    : appName = arguments[0].asString(),
      replacesId = arguments[1].asUint32(),
      appIcon = arguments[2].asString(),
      summary = arguments[3].asString(),
      body = arguments[4].asString(),
      actions = arguments[5].asStringArray().toList(),
      hints = arguments[6].asStringVariantDict(),
      expireTimeout = arguments[7].asInt32();

  final int id;
  final String appName;
  final int replacesId;
  final String appIcon;
  final String summary;
  final String body;
  final List<String> actions;
  final Map<String, DBusValue> hints;
  final int expireTimeout;
}

/// Stands in for the desktop's notification daemon on a D-Bus [client] and
/// records what it receives, as `dbus-monitor` would show it.
class FakeNotificationServer extends DBusObject {
  FakeNotificationServer._(this._client)
    : super(DBusObjectPath('/org/freedesktop/Notifications'));

  static const _name = 'org.freedesktop.Notifications';
  static const _closedByApp = 3;

  static Future<FakeNotificationServer> start(DBusClient client) async {
    final server = FakeNotificationServer._(client);
    await client.registerObject(server);
    await client.requestName(_name);
    return server;
  }

  /// Sends the server's signals without owning its bus name.
  FakeNotificationServer.impostor(this._client)
    : super(DBusObjectPath('/org/freedesktop/Notifications'));

  Future<void> register() => _client.registerObject(this);

  final DBusClient _client;
  final List<ReceivedNotification> received = [];
  final List<int> closedIds = [];
  final StreamController<ReceivedNotification> _arrivals =
      StreamController.broadcast(sync: true);
  final StreamController<int> _closes = StreamController.broadcast(sync: true);
  int _lastId = 0;

  /// What `GetCapabilities` answers.
  List<String> capabilities = const [];

  /// While set, `Notify` calls are received but not answered.
  Completer<void>? replyGate;

  /// While set, `GetCapabilities` calls are received but not answered.
  Completer<void>? capabilitiesGate;
  final StreamController<void> _capabilityQuestions =
      StreamController.broadcast(sync: true);

  /// Each `GetCapabilities` call, as it comes in.
  Stream<void> get capabilityQuestions => _capabilityQuestions.stream;

  /// Whether a notification the app closes is told closed, as real servers
  /// do; unset, the server has not got round to it yet.
  bool tellsCloses = true;

  Stream<ReceivedNotification> get arrivals => _arrivals.stream;
  Stream<int> get closes => _closes.stream;

  Future<void> stop() => _client.close();

  /// Gives up the server's name but stays connected, so that a held-back
  /// answer can still arrive from what is no longer the server.
  Future<void> resign() => _client.releaseName(_name);

  /// Clicks the notification, which closes it like real servers do.
  Future<void> click(int id) async {
    await emitSignal(_name, 'ActionInvoked', [
      DBusUint32(id),
      const DBusString('default'),
    ]);
    await expire(id);
  }

  /// Presses a button of the notification, which closes it like real servers
  /// do unless they keep it around.
  Future<void> invoke(int id, String action) =>
      emitSignal(_name, 'ActionInvoked', [DBusUint32(id), DBusString(action)]);

  /// Hands the token of the click on a notification along, which servers
  /// send just before the click itself.
  Future<void> activationToken(int id, String token) =>
      emitSignal(_name, 'ActivationToken', [DBusUint32(id), DBusString(token)]);

  /// Submits the notification's reply field.
  Future<void> reply(int id, String text) => emitSignal(
    _name,
    'NotificationReplied',
    [DBusUint32(id), DBusString(text)],
  );

  /// Closes the notification on the user's request.
  Future<void> dismiss(int id) => emitSignal(_name, 'NotificationClosed', [
    DBusUint32(id),
    const DBusUint32(2),
  ]);

  Future<void> expire(int id) => emitSignal(_name, 'NotificationClosed', [
    DBusUint32(id),
    const DBusUint32(1),
  ]);

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    switch (methodCall.name) {
      case 'Notify':
        final replacesId = methodCall.values[1].asUint32();
        final id = replacesId != 0 ? replacesId : ++_lastId;
        final notification = ReceivedNotification(id, methodCall.values);
        // Taken before the arrival is told, as whoever hears of it may set
        // the gate for the next one.
        final gate = replyGate;
        received.add(notification);
        _arrivals.add(notification);
        await gate?.future;
        return DBusMethodSuccessResponse([DBusUint32(id)]);
      case 'GetCapabilities':
        _capabilityQuestions.add(null);
        await capabilitiesGate?.future;
        return DBusMethodSuccessResponse([DBusArray.string(capabilities)]);
      case 'CloseNotification':
        final id = methodCall.values[0].asUint32();
        closedIds.add(id);
        _closes.add(id);
        if (tellsCloses) {
          await emitSignal(_name, 'NotificationClosed', [
            DBusUint32(id),
            const DBusUint32(_closedByApp),
          ]);
        }
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }
}
