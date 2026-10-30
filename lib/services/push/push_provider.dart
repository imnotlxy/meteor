import 'dart:io';

import 'package:flutter/foundation.dart';

/// Available push transports. New transports (UnifiedPush, a plain
/// background-sync fallback, ...) are added here and get their own
/// [PushProvider] implementation; everything else in the app only talks to the
/// abstraction.
enum PushProviderKind {
  disabled(id: 'disabled'),
  fcm(id: 'fcm');

  const PushProviderKind({required this.id});

  /// Stable identifier persisted in settings.
  final String id;

  bool get isSupportedOnThisPlatform {
    if (kIsWeb) {
      return this == disabled;
    }
    return switch (this) {
      disabled => true,
      fcm => Platform.isAndroid || Platform.isIOS || Platform.isMacOS,
    };
  }

  static List<PushProviderKind> get supportedOnThisPlatform =>
      values.where((kind) => kind.isSupportedOnThisPlatform).toList();

  /// FCM wherever it is available, otherwise no push at all.
  static PushProviderKind get platformDefault =>
      fcm.isSupportedOnThisPlatform ? fcm : disabled;

  static PushProviderKind byId(String? id) {
    for (final kind in values) {
      if (kind.id == id && kind.isSupportedOnThisPlatform) {
        return kind;
      }
    }
    return platformDefault;
  }
}

/// What gets registered with the homeserver as an HTTP pusher.
@immutable
class PushEndpoint {
  const PushEndpoint({
    required this.pushkey,
    required this.appId,
    required this.gatewayUrl,
    this.dataMessage,
  });

  /// Transport-specific device token or endpoint URL.
  final String pushkey;
  final String appId;

  /// Push gateway `POST /_matrix/push/v1/notify` URL.
  final String gatewayUrl;

  /// Gateway-specific payload flavour (`android` / `ios` for hedwig).
  final String? dataMessage;

  @override
  bool operator ==(Object other) =>
      other is PushEndpoint &&
      other.pushkey == pushkey &&
      other.appId == appId &&
      other.gatewayUrl == gatewayUrl &&
      other.dataMessage == dataMessage;

  @override
  int get hashCode => Object.hash(pushkey, appId, gatewayUrl, dataMessage);
}

/// A push received from the gateway in `event_id_only` format.
@immutable
class PushMessage {
  const PushMessage({
    required this.roomId,
    required this.eventId,
    this.unreadCount,
  });

  final String roomId;
  final String eventId;
  final int? unreadCount;

  /// Parses hedwig's data payload (`room_id`, `event_id`, `counts` as a JSON
  /// string). Returns `null` for badge-only pushes without a room.
  static PushMessage? fromData(Map<String, Object?> data) {
    final roomId = data['room_id'];
    final eventId = data['event_id'];
    if (roomId is! String || roomId.isEmpty) {
      return null;
    }
    if (eventId is! String || eventId.isEmpty) {
      return null;
    }
    return PushMessage(
      roomId: roomId,
      eventId: eventId,
      unreadCount: _unreadCount(data['counts']),
    );
  }

  static int? _unreadCount(Object? counts) {
    if (counts is Map) {
      final unread = counts['unread'];
      return unread is num ? unread.toInt() : null;
    }
    if (counts is String && counts.isNotEmpty) {
      final match = RegExp(r'"unread"\s*:\s*(\d+)').firstMatch(counts);
      return match == null ? null : int.tryParse(match.group(1)!);
    }
    return null;
  }
}

/// A push transport. Implementations own the platform SDK; registering the
/// resulting endpoint with the homeserver is the job of `PushManager`.
abstract class PushProvider {
  PushProviderKind get kind;

  /// Initializes the transport and starts listening for endpoint changes and
  /// notification taps. Idempotent.
  Future<void> start();

  /// The room of the notification that cold-launched the app, if any.
  /// Readable without [start], so the tap can be settled against the session
  /// being restored before any pusher exists. Also starts [openedRoomIds],
  /// which may carry the launch tap instead.
  Future<String?> takeLaunchRoomId();

  /// The endpoint to register, or `null` while the transport has none yet
  /// (e.g. APNs token not issued).
  Future<PushEndpoint?> currentEndpoint();

  /// Emits whenever the endpoint changes (token refresh); the manager
  /// re-registers and removes the previous pusher.
  Stream<PushEndpoint> get endpointChanges;

  /// Room ids from notifications the user tapped while the app was not in the
  /// foreground and the tap was delivered by the platform push SDK rather
  /// than by our local notification plugin.
  Stream<String> get openedRoomIds;

  /// Makes the current endpoint unusable (token deletion) so a stale pusher
  /// cannot keep delivering after logout or after switching providers.
  Future<void> invalidateEndpoint();

  Future<void> stop();
}
