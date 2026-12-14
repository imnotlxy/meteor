import 'dart:io';

import 'package:flutter/foundation.dart';

/// Available push transports. New transports (a plain background-sync
/// fallback, ...) are added here and get their own
/// [PushProvider] implementation; everything else in the app only talks to the
/// abstraction.
enum PushProviderKind {
  disabled(id: 'disabled'),
  unifiedPush(id: 'unifiedpush');

  const PushProviderKind({required this.id});

  /// Stable identifier persisted in settings.
  final String id;

  bool get isSupportedOnThisPlatform {
    if (kIsWeb) {
      return this == disabled;
    }
    return switch (this) {
      disabled => true,
      unifiedPush => Platform.isAndroid || Platform.isLinux,
    };
  }

  static List<PushProviderKind> get supportedOnThisPlatform =>
      values.where((kind) => kind.isSupportedOnThisPlatform).toList();
}

/// What gets registered with the homeserver as an HTTP pusher.
@immutable
class PushEndpoint {
  const PushEndpoint({
    required this.pushkey,
    required this.appId,
    required this.gatewayUrl,
  });

  /// The endpoint URL of the distributor.
  final String pushkey;
  final String appId;

  /// Push gateway `POST /_matrix/push/v1/notify` URL.
  final String gatewayUrl;

  @override
  bool operator ==(Object other) =>
      other is PushEndpoint &&
      other.pushkey == pushkey &&
      other.appId == appId &&
      other.gatewayUrl == gatewayUrl;

  @override
  int get hashCode => Object.hash(pushkey, appId, gatewayUrl);
}

/// A push received from the gateway in `event_id_only` format.
@immutable
class PushMessage {
  const PushMessage({
    required this.roomId,
    required this.eventId,
    this.accountId,
    this.unreadCount,
  });

  final String roomId;
  final String eventId;

  /// The account the pusher named, `null` when the push names none.
  final String? accountId;
  final int? unreadCount;
}

/// A push transport. Implementations own the platform SDK; registering the
/// resulting endpoint with the homeserver is the app's job.
abstract class PushProvider {
  /// Initializes the transport and starts listening for endpoint changes and
  /// notification taps. Idempotent.
  Future<void> start();

  /// The push of the notification that cold-launched the app, if any.
  /// Readable without [start], so the tap can be settled against the session
  /// being restored before any pusher exists. Also starts [openedPushes],
  /// which may carry the launch tap instead.
  Future<PushMessage?> takeLaunchPush();

  /// The endpoint to register, or `null` while the transport has none yet.
  Future<PushEndpoint?> currentEndpoint();

  /// Emits whenever the endpoint changes; the manager re-registers and
  /// removes the previous pusher.
  Stream<PushEndpoint> get endpointChanges;

  /// The pushes of notifications the user tapped while the app was not in
  /// the foreground and the tap was delivered by the platform push SDK rather
  /// than by our local notification plugin. Each names the account it is for,
  /// which need not be the one running.
  Stream<PushMessage> get openedPushes;

  /// Emits when the endpoint is gone for good while the app runs on, such as
  /// when a UnifiedPush distributor ends the registration; the manager
  /// removes the pusher.
  Stream<void> get endpointLosses;

  /// Makes the current endpoint unusable so a stale pusher cannot keep
  /// delivering after logout or after switching providers.
  Future<void> invalidateEndpoint();

  Future<void> stop();
}
