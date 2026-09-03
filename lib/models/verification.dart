import 'package:meteor/models/json.dart';

/// Snapshot of the encryption verification state pushed by the Rust hub.
class VerificationStatus {
  final OwnDeviceVerificationStatus ownDeviceStatus;
  final RecoveryState recoveryState;
  final List<VerificationDevice> devices;
  final PendingSasVerificationRequest? pendingSasRequest;
  final SasVerification? activeSas;
  final String? error;

  const VerificationStatus({
    required this.ownDeviceStatus,
    required this.recoveryState,
    required this.devices,
    this.pendingSasRequest,
    this.activeSas,
    this.error,
  });

  factory VerificationStatus.fromJson(JsonMap json) {
    final pendingSasRequest = json.mapOrNull('pendingSasRequest');
    final activeSas = json.mapOrNull('activeSas');
    return VerificationStatus(
      ownDeviceStatus: enumFromJson(
        OwnDeviceVerificationStatus.values,
        json.string('ownDeviceStatus'),
      ),
      recoveryState: enumFromJson(
        RecoveryState.values,
        json.string('recoveryState'),
      ),
      devices: json.list('devices', VerificationDevice.fromJson),
      pendingSasRequest: pendingSasRequest == null
          ? null
          : PendingSasVerificationRequest.fromJson(pendingSasRequest),
      activeSas: activeSas == null ? null : SasVerification.fromJson(activeSas),
      error: json.stringOrNull('error'),
    );
  }
}

enum OwnDeviceVerificationStatus { unknown, verified, unverified }

enum RecoveryState { unknown, enabled, disabled, incomplete }

class VerificationDevice {
  final String deviceId;
  final String? displayName;
  final bool isCurrentDevice;
  final bool isVerified;
  final bool isCrossSigned;

  const VerificationDevice({
    required this.deviceId,
    this.displayName,
    required this.isCurrentDevice,
    required this.isVerified,
    required this.isCrossSigned,
  });

  factory VerificationDevice.fromJson(JsonMap json) {
    return VerificationDevice(
      deviceId: json.string('deviceId'),
      displayName: json.stringOrNull('displayName'),
      isCurrentDevice: json.boolean('isCurrentDevice'),
      isVerified: json.boolean('isVerified'),
      isCrossSigned: json.boolean('isCrossSigned'),
    );
  }
}

class PendingSasVerificationRequest {
  final String userId;
  final String deviceId;
  final bool weStarted;

  const PendingSasVerificationRequest({
    required this.userId,
    required this.deviceId,
    required this.weStarted,
  });

  factory PendingSasVerificationRequest.fromJson(JsonMap json) {
    return PendingSasVerificationRequest(
      userId: json.string('userId'),
      deviceId: json.string('deviceId'),
      weStarted: json.boolean('weStarted'),
    );
  }
}

class SasVerification {
  final String userId;
  final String deviceId;
  final SasVerificationState state;
  final List<VerificationEmoji> emojis;
  final bool weStarted;
  final bool isSelfVerification;

  const SasVerification({
    required this.userId,
    required this.deviceId,
    required this.state,
    required this.emojis,
    required this.weStarted,
    required this.isSelfVerification,
  });

  factory SasVerification.fromJson(JsonMap json) {
    return SasVerification(
      userId: json.string('userId'),
      deviceId: json.string('deviceId'),
      state: enumFromJson(SasVerificationState.values, json.string('state')),
      emojis: json.list('emojis', VerificationEmoji.fromJson),
      weStarted: json.boolean('weStarted'),
      isSelfVerification: json.boolean('isSelfVerification'),
    );
  }
}

enum SasVerificationState {
  requested,
  accepted,
  readyToCompare,
  confirmed,
  done,
  cancelled,
}

class VerificationEmoji {
  final String symbol;
  final String description;

  const VerificationEmoji({required this.symbol, required this.description});

  factory VerificationEmoji.fromJson(JsonMap json) {
    return VerificationEmoji(
      symbol: json.string('symbol'),
      description: json.string('description'),
    );
  }
}

enum UserVerificationStatus { unknown, verified, unverified, noIdentity }

/// Result of `user_verification_status` for a single user.
class UserVerificationStatusResult {
  final String userId;
  final UserVerificationStatus status;
  final String? error;

  const UserVerificationStatusResult({
    required this.userId,
    required this.status,
    this.error,
  });

  factory UserVerificationStatusResult.fromJson(JsonMap json) {
    return UserVerificationStatusResult(
      userId: json.string('userId'),
      status: enumFromJson(
        UserVerificationStatus.values,
        json.string('status'),
      ),
      error: json.stringOrNull('error'),
    );
  }
}
