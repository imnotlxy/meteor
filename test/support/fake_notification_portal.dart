import 'dart:async';

import 'package:dbus/dbus.dart';

/// One `AddNotification` call as the portal received it.
class PortalNotification {
  PortalNotification(this.id, DBusValue notification)
    : fields = notification.asStringVariantDict();

  final String id;
  final Map<String, DBusValue> fields;

  /// The buttons, each as its fields.
  List<Map<String, DBusValue>> get buttons => [
    for (final button in fields['buttons']?.asArray() ?? const <DBusValue>[])
      button.asStringVariantDict(),
  ];
}

/// Stands in for xdg-desktop-portal's notification interface on a D-Bus
/// [client], of the version and with the options a test gives it.
class FakeNotificationPortal extends DBusObject {
  FakeNotificationPortal._(this._client, this.version, this.supportedOptions)
    : super(DBusObjectPath('/org/freedesktop/portal/desktop'));

  static const _name = 'org.freedesktop.portal.Desktop';
  static const _interface = 'org.freedesktop.portal.Notification';

  /// [supportedOptions] is only there from version 2 on.
  static Future<FakeNotificationPortal> start(
    DBusClient client, {
    int version = 2,
    Map<String, DBusValue> supportedOptions = const {},
  }) async {
    final portal = FakeNotificationPortal._(client, version, supportedOptions);
    await client.registerObject(portal);
    await client.requestName(_name);
    return portal;
  }

  final DBusClient _client;
  final int version;
  final Map<String, DBusValue> supportedOptions;
  final List<PortalNotification> added = [];
  final List<String> removed = [];
  final StreamController<String> _removals = StreamController.broadcast(
    sync: true,
  );
  final StreamController<String> _additions = StreamController.broadcast(
    sync: true,
  );
  final StreamController<String> _propertyReads = StreamController.broadcast(
    sync: true,
  );

  /// While set, `AddNotification` calls are received but not answered.
  Completer<void>? replyGate;

  /// While set, property reads are not answered.
  Completer<void>? propertyGate;

  Stream<String> get removals => _removals.stream;
  Stream<String> get additions => _additions.stream;

  /// The name of each property asked for, as it is asked.
  Stream<String> get propertyReads => _propertyReads.stream;

  Future<void> stop() => _client.close();

  /// Presses a button, or with the default action clicks the notification,
  /// with [target] and, from version 2 on, platform data holding [token].
  Future<void> invoke(
    String id,
    String action, {
    DBusValue? target,
    String? token,
  }) => emitSignal(_interface, 'ActionInvoked', [
    DBusString(id),
    DBusString(action),
    DBusArray.variant([
      ?target,
      if (version >= 2)
        DBusDict.stringVariant({
          if (token != null) 'activation-token': DBusString(token),
        }),
    ]),
  ]);

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    _propertyReads.add(name);
    await propertyGate?.future;
    if (interface == _interface) {
      if (name == 'version') {
        return DBusGetPropertyResponse(DBusUint32(version));
      }
      if (name == 'SupportedOptions' && version >= 2) {
        return DBusGetPropertyResponse(
          DBusDict.stringVariant(supportedOptions),
        );
      }
    }
    return DBusMethodErrorResponse.unknownProperty();
  }

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    if (methodCall.interface != _interface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    switch (methodCall.name) {
      case 'AddNotification':
        added.add(
          PortalNotification(
            methodCall.values[0].asString(),
            methodCall.values[1],
          ),
        );
        _additions.add(methodCall.values[0].asString());
        await replyGate?.future;
        return DBusMethodSuccessResponse();
      case 'RemoveNotification':
        final id = methodCall.values[0].asString();
        removed.add(id);
        _removals.add(id);
        return DBusMethodSuccessResponse();
      default:
        return DBusMethodErrorResponse.unknownMethod();
    }
  }
}
