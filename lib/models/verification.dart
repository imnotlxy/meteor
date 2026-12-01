import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/generated/verification.g.dart';

export 'package:meteor/models/generated/verification.g.dart'
    show
        IdentityResetApprovalRequired,
        IdentityResetCancelled,
        IdentityResetDone,
        IdentityResetPasswordRequired,
        IdentityResetStep,
        QrScanResult;

export 'package:meteor/models/generated/verification.g.dart'
    show
        KeyBackupState,
        OwnDeviceVerificationStatus,
        RecoveryState,
        UserVerificationStatus,
        UserVerificationStatusResult,
        VerificationCancelCode,
        VerificationCancellation,
        VerificationDevice,
        VerificationEmoji,
        VerificationFlow,
        VerificationFlowState,
        VerificationStatus;

/// What the user interface asks of a [VerificationFlow].
extension VerificationFlowReading on VerificationFlow {
  bool get isOver =>
      state == VerificationFlowState.done ||
      state == VerificationFlowState.cancelled;
}

/// What the user interface asks of a [VerificationCancellation].
extension VerificationCancellationReading on VerificationCancellation {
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

/// The modules of a QR code, row by row, without its quiet zone. Rust sends
/// them as a string of `0` and `1`, which this reads once.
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

/// What the user interface asks of a [UserVerificationStatus].
extension UserVerificationStatusReading on UserVerificationStatus {
  bool get isChanged =>
      this == UserVerificationStatus.pinViolation ||
      this == UserVerificationStatus.verificationViolation;
}
