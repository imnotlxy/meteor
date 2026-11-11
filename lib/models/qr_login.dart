import 'package:meteor/models/json.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart' show HubErrorCode;

/// How far signing in a new device with a QR code got, on either of the two
/// devices. What a step needs on screen stays for the steps after it.
class QrLoginProgress {
  final int attempt;
  final QrLoginStep step;

  /// Set from [QrLoginStep.showingQr] on, on the device that shows the code.
  final VerificationQrCode? qrCode;

  /// The two digits the device that scanned shows, for the other one to ask.
  final String? checkCode;

  /// What the account's sign-in page shows on the existing device, for the
  /// user to compare with the new one.
  final String? userCode;

  /// Where the existing device lets the user approve the new one.
  final String? verificationUri;
  final QrLoginFailure? failure;
  final HubErrorCode? errorCode;

  const QrLoginProgress({
    required this.attempt,
    required this.step,
    this.qrCode,
    this.checkCode,
    this.userCode,
    this.verificationUri,
    this.failure,
    this.errorCode,
  });

  factory QrLoginProgress.fromJson(JsonMap json) {
    final qrCode = json.mapOrNull('qrCode');
    final errorCode = json.stringOrNull('errorCode');
    return QrLoginProgress(
      attempt: json.integer('attempt'),
      step: enumFromJson(QrLoginStep.values, json.string('step')),
      qrCode: qrCode == null ? null : VerificationQrCode.fromJson(qrCode),
      checkCode: json.stringOrNull('checkCode'),
      userCode: json.stringOrNull('userCode'),
      verificationUri: json.stringOrNull('verificationUri'),
      failure: enumFromJsonOrNull(
        QrLoginFailure.values,
        json.stringOrNull('failure'),
      ),
      errorCode: errorCode == null ? null : HubErrorCode.fromWire(errorCode),
    );
  }

  bool get isOver => step == QrLoginStep.done || step == QrLoginStep.failed;
}

enum QrLoginStep {
  connecting,
  showingQr,

  /// The other device scanned and shows the check code to enter here.
  enteringCheckCode,

  /// This device scanned, and its check code goes into the other one.
  showingCheckCode,
  confirming,

  /// The app has to open [QrLoginProgress.verificationUri] and report it with
  /// `Hub.qrLoginVerificationOpened`.
  openingVerification,
  waitingForApproval,
  finishing,
  done,
  failed,
}

enum QrLoginFailure {
  cancelled,
  otherDeviceCancelled,
  declined,
  expired,
  insecure,
  wrongCheckCode,
  notALoginCode,
  wrongKindOfCode,
  unsupported,
  deviceAlreadyExists,
  deviceNotFound,
  cannotOpenVerification,
  notVerified,
  otherDeviceFailed,
  error,
}

/// Which ways of letting a new device in the account's homeserver allows.
class QrLoginSupport {
  /// This device may scan the code of a new one.
  final bool canScan;

  /// This device may show a code for a new one to scan.
  final bool canShow;

  const QrLoginSupport({required this.canScan, required this.canShow});

  static const none = QrLoginSupport(canScan: false, canShow: false);

  factory QrLoginSupport.fromJson(JsonMap json) => QrLoginSupport(
    canScan: json.boolean('canScan'),
    canShow: json.boolean('canShow'),
  );
}
