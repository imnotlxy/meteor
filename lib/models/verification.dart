import 'package:meteor/models/json.dart';

/// Snapshot of the encryption verification state pushed by the Rust hub.
class VerificationStatus {
  final OwnDeviceVerificationStatus ownDeviceStatus;
  final RecoveryState recoveryState;
  final List<VerificationDevice> devices;
  final List<PendingSasVerificationRequest> pendingSasRequests;
  final SasVerification? activeSas;
  final String? error;

  const VerificationStatus({
    required this.ownDeviceStatus,
    required this.recoveryState,
    required this.devices,
    this.pendingSasRequests = const [],
    this.activeSas,
    this.error,
  });

  factory VerificationStatus.fromJson(JsonMap json) {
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
      pendingSasRequests: json.list(
        'pendingSasRequests',
        PendingSasVerificationRequest.fromJson,
      ),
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

/// A verification request waiting for an answer, identified by
/// ([userId], [flowId]). [weStarted] requests wait for the other side.
class PendingSasVerificationRequest {
  final String userId;
  final String deviceId;
  final String flowId;
  final bool weStarted;

  const PendingSasVerificationRequest({
    required this.userId,
    required this.deviceId,
    required this.flowId,
    required this.weStarted,
  });

  factory PendingSasVerificationRequest.fromJson(JsonMap json) {
    return PendingSasVerificationRequest(
      userId: json.string('userId'),
      deviceId: json.string('deviceId'),
      flowId: json.string('flowId'),
      weStarted: json.boolean('weStarted'),
    );
  }
}

class SasVerification {
  final String userId;
  final String deviceId;
  final String flowId;
  final SasVerificationState state;
  final List<VerificationEmoji> emojis;
  final bool weStarted;
  final bool isSelfVerification;

  const SasVerification({
    required this.userId,
    required this.deviceId,
    required this.flowId,
    required this.state,
    required this.emojis,
    required this.weStarted,
    required this.isSelfVerification,
  });

  factory SasVerification.fromJson(JsonMap json) {
    return SasVerification(
      userId: json.string('userId'),
      deviceId: json.string('deviceId'),
      flowId: json.string('flowId'),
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

/// Why a verification request or emoji comparison ended without success,
/// pushed once per flow by the `verification_cancelled` event.
class VerificationCancellation {
  final String userId;
  final String flowId;
  final bool isSelfVerification;
  final bool cancelledByUs;
  final VerificationCancelCode code;

  /// The SDK's English reason, or the error message for
  /// [VerificationCancelCode.failed].
  final String reason;

  const VerificationCancellation({
    required this.userId,
    required this.flowId,
    required this.isSelfVerification,
    required this.cancelledByUs,
    required this.code,
    required this.reason,
  });

  factory VerificationCancellation.fromJson(JsonMap json) {
    return VerificationCancellation(
      userId: json.string('userId'),
      flowId: json.string('flowId'),
      isSelfVerification: json.boolean('isSelfVerification'),
      cancelledByUs: json.boolean('cancelledByUs'),
      code: enumFromJson(VerificationCancelCode.values, json.string('code')),
      reason: json.string('reason'),
    );
  }

  /// Whether the user needs to be told; a plain cancel of our own and a
  /// request answered on another of our devices are expected outcomes.
  bool get isWorthReporting =>
      !(cancelledByUs && code == VerificationCancelCode.user) &&
      code != VerificationCancelCode.accepted;

  String get title => code == VerificationCancelCode.failed
      ? 'Verification failed'
      : 'Verification cancelled';

  String get description {
    final other = isSelfVerification ? 'Your other device' : userId;
    return switch (code) {
      VerificationCancelCode.user =>
        cancelledByUs
            ? 'You cancelled the verification.'
            : '$other cancelled the verification.',
      VerificationCancelCode.mismatchedSas =>
        cancelledByUs
            ? "You reported that the emoji didn't match. The session was not "
                  'verified.'
            : "$other reported that the emoji didn't match. The session was "
                  'not verified.',
      VerificationCancelCode.timeout => 'The verification timed out.',
      VerificationCancelCode.accepted =>
        'The request was answered on another device.',
      VerificationCancelCode.keyMismatch ||
      VerificationCancelCode.mismatchedCommitment =>
        "The keys didn't match. Someone may be interfering with the "
            'verification.',
      VerificationCancelCode.userMismatch =>
        'The verified user did not match the expected user.',
      VerificationCancelCode.unknownMethod =>
        cancelledByUs
            ? '$other offered a verification method this app does not '
                  'support.'
            : "$other's app does not support emoji verification.",
      VerificationCancelCode.unknownTransaction ||
      VerificationCancelCode.unexpectedMessage ||
      VerificationCancelCode.invalidMessage =>
        cancelledByUs
            ? 'This app received an unexpected message from $other. ($reason)'
            : "$other's app received an unexpected message. ($reason)",
      VerificationCancelCode.other =>
        cancelledByUs ? reason : '$other cancelled: $reason',
      VerificationCancelCode.failed => reason,
    };
  }
}

/// Matrix `m.key.verification.cancel` codes, plus [failed] for flows that
/// stopped because of a local error.
enum VerificationCancelCode {
  user,
  timeout,
  unknownTransaction,
  unknownMethod,
  unexpectedMessage,
  keyMismatch,
  userMismatch,
  invalidMessage,
  accepted,
  mismatchedCommitment,
  mismatchedSas,
  other,
  failed,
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
