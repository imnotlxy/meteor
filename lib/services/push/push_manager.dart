import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/widgets.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/push/disabled_push_provider.dart';
import 'package:meteor/services/push/fcm_registration.dart';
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
  }) : this._(
         settings,
         PushRegistrationStore(dataDir: dataDir),
         _createProvider,
       );

  @visibleForTesting
  PushManager.forTesting({
    required AppSettingsController settings,
    required String dataDir,
    required PushProvider Function(PushProviderKind kind) createProvider,
  }) : this._(
         settings,
         PushRegistrationStore(dataDir: dataDir),
         createProvider,
       );

  PushManager._(this._settings, this._store, this._providerFor);

  static const _registerRetryDelays = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 45),
  ];

  final AppSettingsController _settings;
  final PushRegistrationStore _store;
  final PushProvider Function(PushProviderKind kind) _providerFor;

  void Function(String roomId)? onOpenRoom;

  PushProvider _provider = DisabledPushProvider();
  PushProviderKind _providerKind = PushProviderKind.disabled;
  PushRegistration? _registration;
  bool _authenticated = false;

  /// Cleared once the session present at launch fails to restore or signs
  /// out; a launch tap is only ever opened in that session.
  bool _launchSessionCurrent = true;
  bool _launchTapTaken = false;
  String? _launchTapRoomId;
  bool _started = false;
  bool _disposed = false;

  /// Bumped when a session ends. Work queued or started for an earlier
  /// session must not touch the registration of the next one.
  int _session = 0;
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
    if (!authenticated) {
      _launchSessionCurrent = false;
      _launchTapRoomId = null;
    }
    if (_authenticated == authenticated) {
      return;
    }
    _authenticated = authenticated;
    _enqueue(_reconcile);
  }

  /// Removes the pusher while the access token is still valid, so this device
  /// stops receiving pushes for the account it is leaving. Failures are
  /// swallowed because the homeserver drops the device's pushers on logout
  /// anyway.
  Future<void> removePusherBeforeLogout() => _enqueue(_deleteRegistration);

  /// Forgets the local registration and invalidates the transport token once
  /// the session is gone, however it ended. Work still queued for the old
  /// session may be stuck retrying against the homeserver, so the next
  /// session starts on a fresh queue instead of waiting behind it.
  Future<void> discardRegistrationAfterLogout() {
    _session++;
    _retryTimer?.cancel();
    _retryAttempt = 0;
    _queue = Future.value();
    return _enqueue(() async {
      _registration = null;
      await _store.clear();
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
    if (_settings.pushProviderKind != _providerKind) {
      _enqueue(_reconcile);
    }
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final session = _session;
    final next = _queue
        .then((_) => _disposed || session != _session ? null : action())
        .catchError((Object error) {
          debugPrint('PushManager: $error');
        });
    _queue = next;
    return next;
  }

  Future<void> _reconcile() async {
    _retryTimer?.cancel();
    final desiredKind = _settings.pushProviderKind;

    if (_providerKind != desiredKind) {
      await _switchProvider(desiredKind);
    }
    _listenToProvider();
    await _takeLaunchTap();
    if (!_authenticated) {
      return;
    }
    _openLaunchTap();
    if (_registration != null && _registration!.providerId != desiredKind.id) {
      await _deleteRegistration();
    }
    if (desiredKind == PushProviderKind.disabled) {
      return;
    }

    await _provider.start();
    final endpoint = await _provider.currentEndpoint();
    if (endpoint == null) {
      // The provider will emit through `endpointChanges` once it has one.
      return;
    }
    await _register(endpoint);
  }

  /// Read once, even before the session settles, so the tap is never handed
  /// to an account signed in after the launch session is gone.
  Future<void> _takeLaunchTap() async {
    if (_launchTapTaken) {
      return;
    }
    _launchTapTaken = true;
    final roomId = await _provider.takeLaunchRoomId();
    if (roomId != null && _launchSessionCurrent) {
      _launchTapRoomId = roomId;
    }
  }

  void _openLaunchTap() {
    final roomId = _launchTapRoomId;
    _launchTapRoomId = null;
    if (roomId != null) {
      onOpenRoom?.call(roomId);
    }
  }

  Future<void> _switchProvider(PushProviderKind kind) async {
    await _endpointSubscription?.cancel();
    await _openedSubscription?.cancel();
    _endpointSubscription = null;
    _openedSubscription = null;

    final previous = _provider;
    if (_registration != null &&
        _registration!.providerId == _providerKind.id) {
      await _deleteRegistration();
    }
    await previous.invalidateEndpoint();
    await previous.stop();

    _provider = _providerFor(kind);
    _providerKind = kind;
  }

  static PushProvider _createProvider(PushProviderKind kind) {
    return switch (kind) {
      PushProviderKind.disabled => DisabledPushProvider(),
      PushProviderKind.fcm =>
        fcmTransport?.createProvider() ?? DisabledPushProvider(),
    };
  }

  void _listenToProvider() {
    _endpointSubscription ??= _provider.endpointChanges.listen((endpoint) {
      _enqueue(() => _register(endpoint));
    });
    _openedSubscription ??= _provider.openedRoomIds.listen(_handleOpenedRoom);
  }

  void _handleOpenedRoom(String roomId) {
    if (_authenticated) {
      onOpenRoom?.call(roomId);
    } else if (_launchSessionCurrent) {
      _launchTapRoomId = roomId;
    }
  }

  Future<void> _register(PushEndpoint endpoint) async {
    if (!_authenticated) {
      return;
    }
    final session = _session;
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
      if (session == _session) {
        _scheduleRetry(endpoint);
      }
      return;
    }
    if (session != _session) {
      return;
    }
    _retryAttempt = 0;

    final previous = _registration;
    _registration = PushRegistration(
      providerId: _providerKind.id,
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
      final session = _session;
      await _deletePusher(registration.endpoint);
      if (session != _session) {
        return;
      }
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
