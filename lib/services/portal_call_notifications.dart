import 'dart:async';

import 'package:dbus/dbus.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/linux_notifications.dart';
import 'package:meteor/services/linux_session_bus.dart';
import 'package:meteor/services/notification_record.dart';

/// The notifications of ringing calls through the notification portal, which
/// is how an app in a Flatpak sandbox is meant to reach the desktop's.
///
/// Version 2 of the portal knows calls: an `call.incoming` category and the
/// `call.accept` and `call.decline` purposes of buttons, which a desktop can
/// show as a call. Neither is used unless the portal lists it in its
/// `SupportedOptions`, read once per connection, and every button carries
/// its label, so that a desktop that ignores the purpose still shows a
/// button anyone understands.
///
/// As [LinuxNotifications], nothing here throws when there is no bus or no
/// portal, and nothing waits for the portal to answer before going on.
///
/// The IDs of the calls with a notification up are written down in [record],
/// and those an earlier run left are taken back on connecting: the portal
/// knows the app's notifications by the IDs the app gave them, whichever
/// run of it that was.
class PortalCallNotifications implements CallNotifications {
  PortalCallNotifications({
    DBusClient Function()? connect,
    NotificationRecord? record,
  }) : _leftovers = LeftoverNotifications(record) {
    _bus = LinuxSessionBus(
      probedName: _portalName,
      onConnected: _watchPortal,
      onLost: _forgetPortal,
      connect: connect,
    );
  }

  static const _portalName = 'org.freedesktop.portal.Desktop';
  static const _portalPath = '/org/freedesktop/portal/desktop';
  static const _interface = 'org.freedesktop.portal.Notification';
  static const _openAction = 'call-open';
  static const _answerAction = 'call-accept';
  static const _declineAction = 'call-decline';
  static const _category = 'call.incoming';
  static const _answerPurpose = 'call.accept';
  static const _declinePurpose = 'call.decline';
  static const _activationToken = 'activation-token';

  late final LinuxSessionBus _bus;
  final LeftoverNotifications _leftovers;

  /// Connects ahead of the first call, which is when what an earlier run
  /// left is taken back. As with [LinuxNotifications.start], the app must not
  /// wait for it.
  Future<void> start() => _bus.open();

  @override
  CallNotificationHandlers? callHandlers;

  /// The bus name of the running portal, the only one whose signals count.
  String? _portalOwner;

  /// What the running portal offers, asked once per portal.
  Future<PortalNotificationFeatures>? _features;

  /// The calls whose notification should be up. The portal takes the IDs
  /// from the app, so taking one back needs nothing the portal answered.
  final Map<String, NotifiedCall> _wanted = {};

  Future<void> _watchPortal(DBusClient client) async {
    _bus
      ..listen(
        client.nameOwnerChanged.where((change) => change.name == _portalName),
        (change) {
          _portalOwner = change.newOwner;
          _features = null;
        },
      )
      ..listen(
        DBusSignalStream(
          client,
          interface: _interface,
          path: DBusObjectPath(_portalPath),
          name: 'ActionInvoked',
          signature: DBusSignature('ssav'),
        ).where((signal) => signal.sender == _portalOwner),
        _handleAction,
      );
    _portalOwner = await client.getNameOwner(_portalName);
    unawaited(_removeLeftovers());
  }

  Future<void> _removeLeftovers() async {
    for (final callId in await _leftovers.take()) {
      // Still ringing, so shown again under the same ID.
      if (!_wanted.containsKey(callId)) unawaited(_remove(callId));
    }
    _save();
  }

  void _save() => unawaited(_leftovers.save(_wanted.keys));

  void _forgetPortal() => _features = null;

  void _handleAction(DBusSignal signal) {
    final call = _wanted[signal.values[0].asString()];
    final handlers = callHandlers;
    if (handlers == null || call == null) {
      return;
    }
    final token = _activationTokenOf(signal.values[2].asVariantArray());
    switch (signal.values[1].asString()) {
      case _openAction:
        handlers.onOpened(call, token);
      case _answerAction:
        handlers.onAnswered(call, token);
      case _declineAction:
        handlers.onDeclined(call);
    }
  }

  /// The parameters hold the action's target, then since version 2 the
  /// platform data with the token the app may raise its window with.
  static String? _activationTokenOf(Iterable<DBusValue> parameters) {
    for (final parameter in parameters) {
      if (parameter.signature != DBusSignature('a{sv}')) {
        continue;
      }
      final token = parameter.asStringVariantDict()[_activationToken];
      if (token is DBusString) {
        return token.value;
      }
    }
    return null;
  }

  Future<PortalNotificationFeatures> _featuresOf(DBusClient client) {
    return _features ??= () async {
      final portal = _portal(client);
      final version = await _property(portal, 'version');
      // Unknown before version 2, where asking for it is an error.
      final options = await _property(portal, 'SupportedOptions');
      return PortalNotificationFeatures.of(
        version: version is DBusUint32 ? version.value : 1,
        supportedOptions: options?.signature == DBusSignature('a{sv}')
            ? options!.asStringVariantDict()
            : const {},
      );
    }();
  }

  static Future<DBusValue?> _property(DBusRemoteObject portal, String name) =>
      _orNull(() => portal.getProperty(_interface, name));

  static DBusRemoteObject _portal(DBusClient client) => DBusRemoteObject(
    client,
    name: _portalName,
    path: DBusObjectPath(_portalPath),
  );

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
    final callId = call.callId;
    _wanted[callId] = call;
    _save();
    final added = await _bus.run((client) async {
      final features = await _featuresOf(client);
      // Taken back while the portal was asked what it offers.
      if (!_wanted.containsKey(callId)) {
        return false;
      }
      final notification = portalCallNotification(
        callId: callId,
        title: title,
        body: body,
        labels: labels,
        ringsHere: ringsHere,
        features: features,
      );
      final reply = await _orNull(
        () => _portal(client).callMethod(_interface, 'AddNotification', [
          DBusString(callId),
          notification,
        ], replySignature: DBusSignature.empty),
      );
      return reply != null;
    });
    // Taken back while on its way, after the take-back went out.
    if (added == true && !_wanted.containsKey(callId)) {
      await _remove(callId);
      return false;
    }
    return added == true;
  }

  @override
  Future<void> closeCall(String callId) async {
    if (_wanted.remove(callId) != null) {
      _save();
      await _remove(callId);
    }
  }

  Future<void> _remove(String callId) => _bus.runIfConnected(
    (client) => _orNull(
      () => _portal(client).callMethod(_interface, 'RemoveNotification', [
        DBusString(callId),
      ], replySignature: DBusSignature.empty),
    ),
  );

  /// Null when the portal did not take the call: there is none, or it is of
  /// a version without what was asked.
  static Future<T?> _orNull<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on DBusMethodResponseException {
      return null;
    } on DBusReplySignatureException {
      return null;
    }
  }
}

/// What a notification portal offers beyond version 1, as far as calls go.
class PortalNotificationFeatures {
  const PortalNotificationFeatures({
    this.callCategory = false,
    this.answerPurpose = false,
    this.declinePurpose = false,
    this.namedSounds = false,
  });

  /// [supportedOptions] is the portal's `SupportedOptions` property.
  factory PortalNotificationFeatures.of({
    required int version,
    required Map<String, DBusValue> supportedOptions,
  }) {
    if (version < 2) {
      return const PortalNotificationFeatures();
    }
    Set<String> listed(String option) {
      final values = supportedOptions[option];
      return values?.signature == DBusSignature('as')
          ? values!.asStringArray().toSet()
          : const {};
    }

    final categories = listed('category');
    final purposes = listed('button-purpose');
    return PortalNotificationFeatures(
      callCategory: categories.contains(PortalCallNotifications._category),
      answerPurpose: purposes.contains(PortalCallNotifications._answerPurpose),
      declinePurpose: purposes.contains(
        PortalCallNotifications._declinePurpose,
      ),
      namedSounds: true,
    );
  }

  final bool callCategory;
  final bool answerPurpose;
  final bool declinePurpose;

  /// Whether `sound` takes `silent`, which version 2 brought.
  final bool namedSounds;
}

/// The notification `AddNotification` is given for a call ringing.
DBusDict portalCallNotification({
  required String callId,
  required String title,
  required String body,
  required CallNotificationLabels labels,
  required bool ringsHere,
  required PortalNotificationFeatures features,
}) {
  // Every action names the call, which fills the first parameter of the
  // signal, so that the platform data always comes second.
  final target = DBusString(callId);
  DBusDict button(String action, String label, String? purpose) =>
      DBusDict.stringVariant({
        'label': DBusString(label),
        'action': DBusString(action),
        'target': target,
        if (purpose != null) 'purpose': DBusString(purpose),
      });

  return DBusDict.stringVariant({
    'title': DBusString(title),
    'body': DBusString(body),
    'priority': DBusString(ringsHere ? 'urgent' : 'high'),
    'default-action': const DBusString(PortalCallNotifications._openAction),
    'default-action-target': target,
    'buttons': DBusArray(DBusSignature('a{sv}'), [
      button(
        PortalCallNotifications._declineAction,
        labels.decline,
        features.declinePurpose
            ? PortalCallNotifications._declinePurpose
            : null,
      ),
      button(
        PortalCallNotifications._answerAction,
        labels.answer,
        features.answerPurpose ? PortalCallNotifications._answerPurpose : null,
      ),
    ]),
    if (features.callCategory)
      'category': const DBusString(PortalCallNotifications._category),
    if (ringsHere && features.namedSounds) 'sound': const DBusString('silent'),
  });
}
