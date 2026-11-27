/// The push transport interface shared by the app and the transports that are
/// only compiled into some builds, such as `meteor_fcm`.
library;

import 'dart:convert';

import 'package:meta/meta.dart';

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

const _accountKey = 'meteor_account';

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

  /// Parses hedwig's data payload (`room_id`, `event_id`, `counts` and
  /// `devices` as JSON strings), or Sygnal's, which has the pusher's
  /// `default_payload` at its top level. Returns `null` for badge-only pushes
  /// without a room.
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
      accountId: _accountId(data),
      unreadCount: _unreadCount(data['counts']),
    );
  }

  /// Mirrors `MeteorHub.accountId` in the Notification Service Extensions.
  static String? _accountId(Map<String, Object?> data) {
    final topLevel = data[_accountKey];
    if (topLevel is String && topLevel.isNotEmpty) {
      return topLevel;
    }
    final devices = data['devices'];
    if (devices is! String) {
      return null;
    }
    try {
      final decoded = jsonDecode(devices);
      if (decoded
          case [
            {'data': {'default_payload': {_accountKey: final String account}}},
            ...,
          ]
          when account.isNotEmpty) {
        return account;
      }
    } on FormatException {
      return null;
    }
    return null;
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

  /// The endpoint to register, or `null` while the transport has none yet
  /// (e.g. APNs token not issued).
  Future<PushEndpoint?> currentEndpoint();

  /// Emits whenever the endpoint changes (token refresh); the manager
  /// re-registers and removes the previous pusher.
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

  /// Makes the current endpoint unusable (token deletion) so a stale pusher
  /// cannot keep delivering after logout or after switching providers.
  Future<void> invalidateEndpoint();

  Future<void> stop();
}
