import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/widgets.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/push/disabled_push_provider.dart';
import 'package:meteor/services/push/fcm_push_provider.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/push/push_registration_store.dart';

/// Keeps the homeserver pusher in sync with the selected [PushProviderKind]
/// and the session state.
///
/// Responsibilities: start/stop the active [PushProvider], register its
/// endpoint as a pusher once logged in, re-register on token refresh (deleting
/// the previous pusher), tear everything down when the provider is switched to
/// `Disabled` or the user logs out, and forward notification taps delivered by
/// the platform push SDK to [onOpenRoom].
class PushManager {
  PushManager({
    required AppSettingsController settings,
    required String dataDir,
  }) : this._(settings, PushRegistrationStore(dataDir: dataDir));

  PushManager._(this._settings, this._store);

  static const _registerRetryDelays = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 45),
  ];

  final AppSettingsController _settings;
  final PushRegistrationStore _store;

  void Function(String roomId)? onOpenRoom;

  PushProvider _provider = DisabledPushProvider();
  PushRegistration? _registration;
  bool _authenticated = false;
  bool _started = false;
  bool _disposed = false;
  Future<void> _queue = Future.value();
  StreamSubscription<PushEndpoint>? _endpointSubscription;
  StreamSubscription<String>? _openedSubscription;
  Timer? _retryTimer;
  int _retryAttempt = 0;

  Future<void> start() async {
    if (_started) {
      return;
    }
    _started = true;
    _registration = await _store.load();
    _settings.addListener(_handleSettingsChanged);
    _enqueue(_reconcile);
  }

  void setAuthenticated(bool authenticated) {
    if (_authenticated == authenticated) {
      return;
    }
    _authenticated = authenticated;
    _enqueue(_reconcile);
  }

  /// Removes the pusher and invalidates the transport token. Call before
  /// `Hub.logout` while the session is still valid; failures are swallowed
  /// because the homeserver drops the device's pushers on logout anyway.
  Future<void> unregisterForLogout() {
    return _enqueue(() async {
      await _deleteRegistration();
      await _provider.invalidateEndpoint();
    });
  }

  void dispose() {
    _disposed = true;
    _retryTimer?.cancel();
    _settings.removeListener(_handleSettingsChanged);
    _endpointSubscription?.cancel();
    _openedSubscription?.cancel();
    unawaited(_provider.stop());
  }

  void _handleSettingsChanged() {
    if (_settings.pushProviderKind != _provider.kind) {
      _enqueue(_reconcile);
    }
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final next = _queue.then((_) => _disposed ? null : action()).catchError((
      Object error,
    ) {
      debugPrint('PushManager: $error');
    });
    _queue = next;
    return next;
  }

  Future<void> _reconcile() async {
    _retryTimer?.cancel();
    final desiredKind = _settings.pushProviderKind;

    if (_provider.kind != desiredKind) {
      await _switchProvider(desiredKind);
    }
    if (!_authenticated) {
      return;
    }
    if (_registration != null && _registration!.providerId != desiredKind.id) {
      await _deleteRegistration();
    }
    if (desiredKind == PushProviderKind.disabled) {
      return;
    }

    await _provider.start();
    _listenToProvider();
    final endpoint = await _provider.currentEndpoint();
    if (endpoint == null) {
      // The provider will emit through `endpointChanges` once it has one.
      return;
    }
    await _register(endpoint);
  }

  Future<void> _switchProvider(PushProviderKind kind) async {
    await _endpointSubscription?.cancel();
    await _openedSubscription?.cancel();
    _endpointSubscription = null;
    _openedSubscription = null;

    final previous = _provider;
    if (_registration != null && _registration!.providerId == previous.kind.id) {
      await _deleteRegistration();
    }
    await previous.invalidateEndpoint();
    await previous.stop();

    _provider = switch (kind) {
      PushProviderKind.disabled => DisabledPushProvider(),
      PushProviderKind.fcm => FcmPushProvider(),
    };
  }

  void _listenToProvider() {
    _endpointSubscription ??= _provider.endpointChanges.listen((endpoint) {
      _enqueue(() => _register(endpoint));
    });
    _openedSubscription ??= _provider.openedRoomIds.listen((roomId) {
      onOpenRoom?.call(roomId);
    });
  }

  Future<void> _register(PushEndpoint endpoint) async {
    if (!_authenticated) {
      return;
    }
    try {
      await Hub.setPusher(
        pushkey: endpoint.pushkey,
        appId: endpoint.appId,
        gatewayUrl: endpoint.gatewayUrl,
        dataMessage: endpoint.dataMessage,
        lang: PlatformDispatcher.instance.locale.toLanguageTag(),
      );
    } on HubException catch (error) {
      debugPrint('PushManager: pusher registration failed: $error');
      _scheduleRetry(endpoint);
      return;
    }
    _retryAttempt = 0;

    final previous = _registration;
    _registration = PushRegistration(
      providerId: _provider.kind.id,
      endpoint: endpoint,
    );
    await _store.save(_registration!);

    if (previous != null && previous.endpoint.pushkey != endpoint.pushkey) {
      await _deletePusher(previous.endpoint);
    }
  }

  void _scheduleRetry(PushEndpoint endpoint) {
    if (_retryAttempt >= _registerRetryDelays.length) {
      return;
    }
    final delay = _registerRetryDelays[_retryAttempt++];
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () => _enqueue(() => _register(endpoint)));
  }

  Future<void> _deleteRegistration() async {
    final registration = _registration;
    if (registration == null) {
      return;
    }
    if (_authenticated) {
      await _deletePusher(registration.endpoint);
    }
    _registration = null;
    await _store.clear();
  }

  Future<void> _deletePusher(PushEndpoint endpoint) async {
    try {
      await Hub.deletePusher(pushkey: endpoint.pushkey, appId: endpoint.appId);
    } on HubException catch (error) {
      debugPrint('PushManager: pusher deletion failed: $error');
    }
  }
}

/// Makes the app-wide [PushManager] available below the app root.
class PushManagerScope extends InheritedWidget {
  const PushManagerScope({
    required this.manager,
    required super.child,
    super.key,
  });

  final PushManager manager;

  static PushManager of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<PushManagerScope>();
    assert(scope != null, 'PushManagerScope was not found in the widget tree.');
    return scope!.manager;
  }

  @override
  bool updateShouldNotify(PushManagerScope oldWidget) =>
      manager != oldWidget.manager;
}
