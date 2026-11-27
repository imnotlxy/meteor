import 'dart:async';
import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:meteor_push/meteor_push.dart';

import 'firebase_options.dart';

/// Firebase Cloud Messaging transport (Android, iOS, macOS) talking to a
/// hedwig push gateway.
///
/// On Apple platforms the gateway sends an alert push with `mutable-content`,
/// so the notification service extension renders the message; on Android the
/// gateway sends a data-only message handled by the handler passed to
/// [registerBackgroundHandler]. Pushes arriving while the app is in the
/// foreground are ignored here because the sync-driven
/// `NotificationCoordinator` already covers that case.
class FcmPushProvider implements PushProvider {
  static const appId = 'cc.lxy.meteor';
  static const gatewayUrl = 'https://push.meteor.lxy.cc/_matrix/push/v1/notify';

  static const _tokenRetryDelay = Duration(seconds: 2);
  static const _tokenRetries = 5;

  final StreamController<PushEndpoint> _endpointChanges =
      StreamController.broadcast();
  final StreamController<PushMessage> _openedPushes =
      StreamController.broadcast();
  StreamSubscription<String>? _tokenSubscription;
  StreamSubscription<RemoteMessage>? _openedSubscription;
  bool _started = false;

  /// Bumped by [stop], so a [start] still awaiting Firebase or the permission
  /// prompt does not subscribe or re-enable auto-init after being stopped.
  int _generation = 0;

  /// Initializes the Firebase app once per isolate.
  static Future<void> ensureFirebaseInitialized() async {
    if (Firebase.apps.isNotEmpty) {
      return;
    }
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  }

  /// Must run in `main()` before `runApp` on Android so data messages can be
  /// handled while the app is not running. Harmless when the provider is
  /// disabled: without a registered pusher nothing arrives.
  ///
  /// [handler] runs on a background isolate, so it must be a top-level or
  /// static function annotated with `@pragma('vm:entry-point')`.
  static Future<void> registerBackgroundHandler(
    BackgroundMessageHandler handler,
  ) async {
    if (!Platform.isAndroid) {
      return;
    }
    await ensureFirebaseInitialized();
    FirebaseMessaging.onBackgroundMessage(handler);
  }

  @override
  Future<void> start() async {
    if (_started) {
      return;
    }
    _started = true;
    final generation = _generation;
    bool stopped() => generation != _generation;

    await ensureFirebaseInitialized();
    if (stopped()) {
      return;
    }
    final messaging = FirebaseMessaging.instance;
    await messaging.setAutoInitEnabled(true);
    if (stopped()) {
      return;
    }

    if (Platform.isIOS || Platform.isMacOS) {
      // Foreground pushes are duplicated by the sync-driven coordinator;
      // keep the badge so the server-side unread count still applies.
      await messaging.setForegroundNotificationPresentationOptions(
        alert: false,
        badge: true,
        sound: false,
      );
    }
    await messaging.requestPermission();
    if (stopped()) {
      return;
    }

    // The FID-based `register()` API replacing the token calls yields an
    // installation ID, which Matrix push gateways cannot deliver to; they
    // need the FCM registration token.
    // ignore: deprecated_member_use
    _tokenSubscription = messaging.onTokenRefresh.listen((token) {
      _endpointChanges.add(_endpointForToken(token));
    });
    _listenForOpenedMessages();
  }

  @override
  Future<PushMessage?> takeLaunchPush() async {
    final generation = _generation;
    await ensureFirebaseInitialized();
    // Once the initial message has been read, Apple platforms deliver a launch
    // response that arrives late through `onMessageOpenedApp` instead.
    if (generation == _generation) {
      _listenForOpenedMessages();
    }
    final initialMessage = await FirebaseMessaging.instance.getInitialMessage();
    return initialMessage == null
        ? null
        : PushMessage.fromData(initialMessage.data);
  }

  @override
  Future<PushEndpoint?> currentEndpoint() async {
    final generation = _generation;
    await start();
    final messaging = FirebaseMessaging.instance;
    // On Apple platforms the FCM token is only issued once APNs has handed
    // out its token, which happens asynchronously after permission is granted.
    for (var attempt = 0; attempt < _tokenRetries; attempt++) {
      if (generation != _generation) {
        return null;
      }
      try {
        // ignore: deprecated_member_use
        final token = await messaging.getToken();
        if (token != null && token.isNotEmpty) {
          return _endpointForToken(token);
        }
      } on FirebaseException {
        // Typically `apns-token-not-set`; retry below.
      }
      await Future<void>.delayed(_tokenRetryDelay);
    }
    return null;
  }

  @override
  Stream<PushEndpoint> get endpointChanges => _endpointChanges.stream;

  @override
  Stream<PushMessage> get openedPushes => _openedPushes.stream;

  /// A token is never lost for good, only replaced.
  @override
  Stream<void> get endpointLosses => const Stream.empty();

  @override
  Future<void> invalidateEndpoint() async {
    if (Firebase.apps.isEmpty) {
      return;
    }
    try {
      // ignore: deprecated_member_use
      await FirebaseMessaging.instance.deleteToken();
    } on FirebaseException {
      // The pusher is removed server-side regardless.
    }
  }

  @override
  Future<void> stop() async {
    _generation++;
    await _openedSubscription?.cancel();
    _openedSubscription = null;
    if (!_started) {
      return;
    }
    _started = false;
    await _tokenSubscription?.cancel();
    _tokenSubscription = null;
    if (Firebase.apps.isNotEmpty) {
      await FirebaseMessaging.instance.setAutoInitEnabled(false);
    }
  }

  void _listenForOpenedMessages() {
    _openedSubscription ??= FirebaseMessaging.onMessageOpenedApp.listen(
      _handleOpenedMessage,
    );
  }

  void _handleOpenedMessage(RemoteMessage message) {
    final push = PushMessage.fromData(message.data);
    if (push != null) {
      _openedPushes.add(push);
    }
  }

  static PushEndpoint _endpointForToken(String token) {
    return PushEndpoint(
      pushkey: token,
      appId: appId,
      gatewayUrl: gatewayUrl,
      dataMessage: Platform.isAndroid ? 'android' : 'ios',
    );
  }
}
