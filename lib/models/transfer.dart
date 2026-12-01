import 'package:meteor/models/generated/transfers.g.dart';

export 'package:meteor/models/generated/transfers.g.dart' show Transfer;

export 'package:meteor/models/generated/transfers.g.dart'
    show TransferDirection, TransferFailure, TransferPhase;

/// What the user interface asks of a [Transfer].
extension TransferReading on Transfer {
  bool get isActive => phase.isActive;

  /// Over for good: dismissing it loses nothing. A failed upload is not, as
  /// its message still waits in the send queue.
  bool get isFinished => switch (phase) {
    TransferPhase.completed || TransferPhase.cancelled => true,
    TransferPhase.failed => direction == TransferDirection.download,
    _ => false,
  };

  /// Still under way, including an upload the send queue retries by itself.
  bool get isPending =>
      isActive || (phase == TransferPhase.failed && retriesAutomatically);

  /// Between 0 and 1 while bytes are being counted against a known total;
  /// `null` when the phase cannot measure itself or the size is unknown.
  double? get fraction {
    final total = totalBytes;
    if (!phase.isMeasured || total == null || total <= 0) {
      return null;
    }
    return (transferredBytes / total).clamp(0.0, 1.0);
  }
}

/// What the user interface asks of a [TransferPhase].
extension TransferPhaseReading on TransferPhase {
  bool get isActive => switch (this) {
    TransferPhase.completed ||
    TransferPhase.failed ||
    TransferPhase.cancelled => false,
    _ => true,
  };

  /// The phases that count bytes as they go; the others report nothing until
  /// they are over.
  bool get isMeasured => switch (this) {
    TransferPhase.uploading ||
    TransferPhase.downloading ||
    TransferPhase.decrypting ||
    TransferPhase.saving => true,
    _ => false,
  };
}
