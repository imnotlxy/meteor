import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/widgets.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';
import 'package:meteor/services/push/disabled_push_provider.dart';
import 'package:meteor/services/push/fcm_registration.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/push/push_registration_store.dart';
import 'package:meteor/services/push/unified_push/push_gateway_choice.dart';
import 'package:meteor/services/push/unified_push/unified_push_background.dart';
import 'package:meteor/services/push/unified_push/unified_push_provider.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart'
    show AndroidUnifiedPushConnector;

/// Keeps the homeserver pusher in sync with the selected [PushProviderKind]
/// and the session state.
///
/// Responsibilities: start/stop the active [PushProvider], register its
/// endpoint as a pusher once logged in, re-register on token refresh (deleting
/// the previous pusher), tear everything down when the provider is switched to
/// `Disabled` or the user logs out, and forward notification taps delivered by
/// the platform push SDK to the [NotificationTapRouter].
class PushManager {
  PushManager({
    required AppSettingsController settings,
    required NotificationTapRouter taps,
    required String dataDir,
  }) : this._(
         settings,
         taps,
         PushRegistrationStore(dataDir: dataDir),
         (kind) => _createProvider(kind, dataDir),
       );

  @visibleForTesting
  PushManager.forTesting({
    required AppSettingsController settings,
    required NotificationTapRouter taps,
    required String dataDir,
    required PushProvider Function(PushProviderKind kind) createProvider,
    PushRegistrationStore? store,
  }) : this._(
         settings,
         taps,
         store ?? PushRegistrationStore(dataDir: dataDir),
         createProvider,
       );

  PushManager._(this._settings, this._taps, this._store, this._providerFor);

  static const _registerRetryDelays = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 45),
  ];

  final AppSettingsController _settings;
  final NotificationTapRouter _taps;
  final PushRegistrationStore _store;
  final PushProvider Function(PushProviderKind kind) _providerFor;

  PushProvider _provider = DisabledPushProvider();
  PushProviderKind _providerKind = PushProviderKind.disabled;
  PushRegistration? _registration;
  bool _authenticated = false;
  bool _launchTapTaken = false;
  bool _started = false;
  bool _disposed = false;

  /// Bumped when a session ends. Work queued or started for an earlier
  /// session must not touch the registration of the next one.
  int _session = 0;
  Future<void> _queue = Future.value();
  StreamSubscription<PushEndpoint>? _endpointSubscription;
  StreamSubscription<PushMessage>? _openedSubscription;
  StreamSubscription<void>? _lossSubscription;
  Timer? _retryTimer;
  int _retryAttempt = 0;

  /// Counts the attempts at registering, so that a loss the provider told of
  /// before one is not taken for the endpoint registered after it.
  int _registerAttempts = 0;

  /// Loading the stored registration is the first queued step, so a
  /// reconcile triggered by [setAuthenticated] or a settings change always
  /// sees it and never registers a pusher the load then overwrites.
  Future<void> start() {
    if (_started || _disposed) {
      return Future.value();
    }
    _started = true;
    _settings.addListener(_handleSettingsChanged);
    _enqueue(_loadRegistration);
    return _enqueue(_reconcile);
  }

  /// Completes once the work queued so far is done.
  @visibleForTesting
  Future<void> get idle => _enqueue(() async {});

  /// Whether a registration that failed waits to be tried again.
  @visibleForTesting
  bool get retryPending => _retryTimer?.isActive ?? false;

  void setAuthenticated(bool authenticated) {
    if (_authenticated == authenticated) {
      return;
    }
    _authenticated = authenticated;
    if (_started) {
      _enqueue(_reconcile);
    }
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
    _lossSubscription?.cancel();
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

  Future<void> _loadRegistration() async {
    final session = _session;
    final registration = await _store.load();
    if (session == _session) {
      _registration = registration;
    }
  }

  /// [dispose] does not wait for a reconcile in flight, so it checks after
  /// every step whether it may still start or subscribe to anything.
  Future<void> _reconcile() async {
    _retryTimer?.cancel();
    final desiredKind = _settings.pushProviderKind;

    if (_providerKind != desiredKind) {
      await _switchProvider(desiredKind);
    }
    if (_disposed) {
      return;
    }
    _listenToProvider();
    await _takeLaunchTap();
    if (!_authenticated || _disposed) {
      return;
    }
    if (_registration != null && _registration!.providerId != desiredKind.id) {
      await _deleteRegistration();
    }
    if (desiredKind == PushProviderKind.disabled || _disposed) {
      return;
    }

    final provider = _provider;
    await provider.start();
    if (_disposed) {
      // dispose() stopped the provider before this start finished, so whatever
      // the start set up afterwards is still running.
      await provider.stop();
      return;
    }
    final endpoint = await provider.currentEndpoint();
    if (endpoint == null || _disposed) {
      // Without an endpoint yet, the provider will emit through
      // `endpointChanges` once it has one.
      return;
    }
    await _register(endpoint);
  }

  /// Read once, even before the session settles; [_taps] drops it if the
  /// launch session it belongs to is gone by the time it is read.
  Future<void> _takeLaunchTap() async {
    if (_launchTapTaken) {
      return;
    }
    _launchTapTaken = true;
    final push = await _provider.takeLaunchPush();
    if (push != null) {
      _taps.openLaunchTap(_targetOf(push));
    }
  }

  Future<void> _switchProvider(PushProviderKind kind) async {
    await _endpointSubscription?.cancel();
    await _openedSubscription?.cancel();
    await _lossSubscription?.cancel();
    _endpointSubscription = null;
    _openedSubscription = null;
    _lossSubscription = null;

    final previous = _provider;
    if (_registration != null &&
        _registration!.providerId == _providerKind.id) {
      await _deleteRegistration();
    }
    await previous.invalidateEndpoint();
    await previous.stop();
    if (_disposed) {
      return;
    }

    _provider = _providerFor(kind);
    _providerKind = kind;
  }

  static PushProvider _createProvider(PushProviderKind kind, String dataDir) {
    return switch (kind) {
      PushProviderKind.disabled => DisabledPushProvider(),
      PushProviderKind.fcm =>
        fcmTransport?.createProvider() ?? DisabledPushProvider(),
      PushProviderKind.unifiedPush => switch (unifiedPushConnector(dataDir)) {
        final connector? => UnifiedPushProvider(
          connector: connector,
          gateways: PushGatewayChoice(dataDir: dataDir),
          beforeStart: Platform.isAndroid
              ? () => AndroidUnifiedPushConnector.setBackgroundHandler(
                  unifiedPushBackgroundMain,
                )
              : null,
        ),
        null => DisabledPushProvider(),
      },
    };
  }

  void _listenToProvider() {
    _endpointSubscription ??= _provider.endpointChanges.listen((endpoint) {
      _enqueue(() => _register(endpoint));
    });
    _openedSubscription ??= _provider.openedPushes.listen(
      (push) => _taps.open(_targetOf(push)),
    );
    _lossSubscription ??= _provider.endpointLosses.listen((_) {
      final attemptsBefore = _registerAttempts;
      _enqueue(() => _dropLostRegistration(attemptsBefore));
    });
  }

  /// The endpoint behind the provider's pusher is gone, so the pusher only
  /// makes the homeserver push into nothing. A registration attempted since
  /// the loss was told of is of a later endpoint, which stays.
  Future<void> _dropLostRegistration(int attemptsBefore) async {
    if (_registerAttempts != attemptsBefore) {
      return;
    }
    // A retry would register the lost endpoint again.
    _retryTimer?.cancel();
    _retryAttempt = 0;
    if (_registration?.providerId == _providerKind.id) {
      await _deleteRegistration();
    }
  }

  /// A push names the account its pusher was registered for, so that the tap
  /// opens the room there rather than in whichever account is in front.
  static NotificationTarget _targetOf(PushMessage push) => NotificationTarget(
    roomId: push.roomId,
    accountId: push.accountId,
    eventId: push.eventId,
  );

  Future<void> _register(PushEndpoint endpoint) async {
    if (!_authenticated || _disposed) {
      return;
    }
    _registerAttempts++;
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
