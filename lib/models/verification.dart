import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/json.dart';

/// Snapshot of the encryption verification state pushed by the Rust hub.
class VerificationStatus {
  final OwnDeviceVerificationStatus ownDeviceStatus;
  final RecoveryState recoveryState;
  final KeyBackupState keyBackupState;
  final List<VerificationDevice> devices;
  final List<VerificationFlow> flows;
  final String? error;

  const VerificationStatus({
    required this.ownDeviceStatus,
    required this.recoveryState,
    required this.keyBackupState,
    required this.devices,
    this.flows = const [],
    this.error,
  });

  factory VerificationStatus.fromJson(JsonMap json) {
    return VerificationStatus(
      ownDeviceStatus: enumFromJson(
        OwnDeviceVerificationStatus.values,
        json.string('ownDeviceStatus'),
      ),
      recoveryState: enumFromJson(
        RecoveryState.values,
        json.string('recoveryState'),
      ),
      keyBackupState: enumFromJson(
        KeyBackupState.values,
        json.string('keyBackupState'),
      ),
      devices: json.list('devices', VerificationDevice.fromJson),
      flows: json.list('flows', VerificationFlow.fromJson),
      error: json.stringOrNull('error'),
    );
  }
}

enum OwnDeviceVerificationStatus { unknown, verified, unverified }

enum RecoveryState { unknown, enabled, disabled, incomplete }

/// Whether this device can use the account's key backup. [missingKey] means
/// the server holds a backup this device has no key for, so creating one
/// would fail; [unknown] means the server could not be asked.
enum KeyBackupState { unknown, active, missingKey, notSetUp }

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

/// One emoji verification, from the request until the UI dismisses its
/// outcome, identified by ([userId], [flowId]).
class VerificationFlow {
  final String userId;

  /// Empty until the other side answers a request sent to all of a user's
  /// devices.
  final String deviceId;
  final String flowId;
  final bool weStarted;
  final bool isSelfVerification;
  final VerificationFlowState state;

  /// Whether the user can start the emoji comparison: we accepted the
  /// request and the other side has not started it.
  final bool canStart;

  /// Whether the user can scan the other device's QR code: this device has
  /// a camera, the other one shows codes, and nothing was scanned or
  /// compared yet.
  final bool canScanQrCode;
  final List<VerificationEmoji> emojis;

  /// Set while [VerificationFlowState.showingQrCode].
  final VerificationQrCode? qrCode;
  final VerificationCancellation? cancellation;

  const VerificationFlow({
    required this.userId,
    required this.deviceId,
    required this.flowId,
    required this.weStarted,
    required this.isSelfVerification,
    required this.state,
    this.canStart = false,
    this.canScanQrCode = false,
    this.emojis = const [],
    this.qrCode,
    this.cancellation,
  });

  factory VerificationFlow.fromJson(JsonMap json) {
    final cancellation = json.mapOrNull('cancellation');
    final qrCode = json.mapOrNull('qrCode');
    return VerificationFlow(
      userId: json.string('userId'),
      deviceId: json.string('deviceId'),
      flowId: json.string('flowId'),
      weStarted: json.boolean('weStarted'),
      isSelfVerification: json.boolean('isSelfVerification'),
      state: enumFromJson(VerificationFlowState.values, json.string('state')),
      canStart: json.boolean('canStart'),
      canScanQrCode: json.boolean('canScanQrCode'),
      emojis: json.list('emojis', VerificationEmoji.fromJson),
      qrCode: qrCode == null ? null : VerificationQrCode.fromJson(qrCode),
      cancellation: cancellation == null
          ? null
          : VerificationCancellation.fromJson(cancellation),
    );
  }

  bool get isOver =>
      state == VerificationFlowState.done ||
      state == VerificationFlowState.cancelled;
}

/// [ready] lasts until both sides exchanged keys, including while the side
/// that did not start waits for the other one to begin the comparison.
/// [showingQrCode] replaces it while this device shows a QR code, and
/// [qrScanned] waits for the user to confirm what the scanning device shows.
enum VerificationFlowState {
  requested,
  ready,
  showingQrCode,
  qrScanned,
  readyToCompare,
  confirmed,
  done,
  cancelled,
}

/// What came of scanning the other device's QR code. Mirrors
/// `VerificationScanResultData` in `native/meteor-dto/src/verification.rs`.
enum QrScanResult {
  /// The flow goes on, waiting for the other device to confirm.
  scanned,
  notVerificationCode,

  /// The code belongs to another verification, as an old one would.
  otherVerification,

  /// The code shows other keys than those being verified; the flow was
  /// cancelled.
  keysMismatch,

  /// The flow moved on or ended before the scan.
  tooLate,
}

/// Why a verification request or emoji comparison ended without success.
class VerificationCancellation {
  final String userId;
  final String flowId;
  final bool isSelfVerification;
  final bool cancelledByUs;
  final VerificationCancelCode code;

  /// The crypto library's English reason, or the error message for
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

  String title(AppLocalizations l10n) => code == VerificationCancelCode.failed
      ? l10n.verificationFailedTitle
      : l10n.verificationCancelledTitle;

  String description(AppLocalizations l10n) {
    final party = isSelfVerification ? 'self' : 'user';
    return switch (code) {
      VerificationCancelCode.user =>
        cancelledByUs
            ? l10n.verificationCancelledByYou
            : l10n.verificationCancelledByOther(party, userId),
      VerificationCancelCode.mismatchedSas =>
        cancelledByUs
            ? l10n.verificationEmojiMismatchByYou
            : l10n.verificationEmojiMismatchByOther(party, userId),
      VerificationCancelCode.timeout => l10n.verificationTimedOut,
      VerificationCancelCode.accepted => l10n.verificationAnsweredElsewhere,
      VerificationCancelCode.keyMismatch ||
      VerificationCancelCode.mismatchedCommitment =>
        l10n.verificationKeyMismatch,
      VerificationCancelCode.userMismatch => l10n.verificationUserMismatch,
      VerificationCancelCode.unknownMethod =>
        cancelledByUs
            ? l10n.verificationUnsupportedMethodOffered(party, userId)
            : l10n.verificationEmojiUnsupported(party, userId),
      VerificationCancelCode.unknownTransaction ||
      VerificationCancelCode.unexpectedMessage ||
      VerificationCancelCode.invalidMessage =>
        cancelledByUs
            ? l10n.verificationUnexpectedMessageReceived(party, userId, reason)
            : l10n.verificationOtherAppUnexpectedMessage(party, userId, reason),
      VerificationCancelCode.other =>
        cancelledByUs
            ? reason
            : l10n.verificationCancelledWithReason(party, userId, reason),
      VerificationCancelCode.failed => reason,
      VerificationCancelCode.scanNotConfirmed =>
        l10n.verificationScanNotConfirmed(party, userId),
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

  /// The user said the device that scanned our QR code did not show success.
  scanNotConfirmed,
}

/// The modules of a QR code, row by row, without its quiet zone.
class VerificationQrCode {
  final int size;
  final List<bool> modules;

  const VerificationQrCode({required this.size, required this.modules});

  factory VerificationQrCode.fromJson(JsonMap json) {
    return VerificationQrCode(
      size: json.integer('size'),
      modules: [
        for (final unit in json.string('modules').codeUnits) unit == 0x31,
      ],
    );
  }

  bool isDark(int row, int column) => modules[row * size + column];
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

/// How far the signed-in user trusts another user's encryption identity.
enum UserVerificationStatus {
  unknown,
  verified,
  unverified,
  noIdentity,

  /// The unverified identity changed since the user last accepted it.
  pinViolation,

  /// The identity changed after the user had verified it.
  verificationViolation;

  bool get isChanged => this == pinViolation || this == verificationViolation;
}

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

/// Where an encryption identity reset stands after a hub command drove it.
sealed class IdentityResetStep {
  const IdentityResetStep();

  factory IdentityResetStep.fromJson(JsonMap json) {
    return switch (json.string('kind')) {
      'done' => const IdentityResetDone(),
      'passwordRequired' => IdentityResetPasswordRequired(
        passwordRejected: json.boolean('passwordRejected'),
      ),
      'oauthApprovalRequired' => IdentityResetApprovalRequired(
        approvalUrl: json.string('approvalUrl'),
      ),
      'cancelled' => const IdentityResetCancelled(),
      final kind => throw FormatException('Unknown identity reset step: $kind'),
    };
  }
}

class IdentityResetDone extends IdentityResetStep {
  const IdentityResetDone();
}

class IdentityResetPasswordRequired extends IdentityResetStep {
  /// Whether the homeserver turned the previous password down.
  final bool passwordRejected;

  const IdentityResetPasswordRequired({required this.passwordRejected});
}

/// The user approves the reset in the browser at [approvalUrl].
class IdentityResetApprovalRequired extends IdentityResetStep {
  final String approvalUrl;

  const IdentityResetApprovalRequired({required this.approvalUrl});
}

class IdentityResetCancelled extends IdentityResetStep {
  const IdentityResetCancelled();
}
