/// The wording and controls every view of an attachment transfer shares, so a
/// file bubble, an uploading local echo and the transfers list describe the
/// same transfer the same way.
library;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/transfer.dart';

String formatFileSize(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  const units = <String>['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unitIndex = 0;
  while (value >= 1024 && unitIndex < units.length - 1) {
    value /= 1024;
    unitIndex++;
  }
  final digits = value >= 10 ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unitIndex]}';
}

String transferFailureLabel(AppLocalizations l10n, TransferFailure? failure) =>
    switch (failure) {
      TransferFailure.network => l10n.transferFailureNetwork,
      TransferFailure.timeout => l10n.transferFailureTimeout,
      TransferFailure.rateLimited => l10n.transferFailureRateLimited,
      TransferFailure.forbidden => l10n.transferFailureForbidden,
      TransferFailure.signedOut => l10n.transferFailureSignedOut,
      TransferFailure.notFound => l10n.transferFailureNotFound,
      TransferFailure.tooLarge => l10n.transferFailureTooLarge,
      TransferFailure.server => l10n.transferFailureServer,
      TransferFailure.unsupported => l10n.transferFailureUnsupported,
      TransferFailure.invalid => l10n.transferFailureInvalid,
      TransferFailure.decryption => l10n.transferFailureDecryption,
      TransferFailure.saveDenied => l10n.transferFailureSaveDenied,
      TransferFailure.storageFull => l10n.transferFailureStorageFull,
      TransferFailure.fileChanged => l10n.transferFailureFileChanged,
      TransferFailure.unknown || null => l10n.transferFailureUnknown,
    };

/// What the transfer is doing, with the bytes counted so far while a phase
/// measures them, e.g. "Downloading… · 1.2 MB of 5.0 MB".
String transferStatusLabel(AppLocalizations l10n, Transfer transfer) {
  final isUpload = transfer.direction == TransferDirection.upload;
  final phase = switch (transfer.phase) {
    TransferPhase.preparing =>
      isUpload ? l10n.transferPreparingUpload : l10n.transferPreparingDownload,
    TransferPhase.encrypting => l10n.transferEncrypting,
    TransferPhase.uploading => l10n.transferUploading,
    TransferPhase.sending => l10n.transferSending,
    TransferPhase.downloading => l10n.transferDownloading,
    TransferPhase.decrypting => l10n.transferDecrypting,
    TransferPhase.saving => l10n.transferSaving,
    TransferPhase.completed =>
      isUpload ? l10n.transferSent : l10n.transferSaved,
    TransferPhase.cancelled => l10n.transferCancelled,
    TransferPhase.failed when transfer.retriesAutomatically =>
      l10n.transferWaitingToRetry,
    TransferPhase.failed =>
      '${isUpload ? l10n.transferUploadFailed : l10n.transferDownloadFailed}'
          ' · ${transferFailureLabel(l10n, transfer.failure)}',
  };
  final bytes = _bytesLabel(l10n, transfer);
  return bytes == null ? phase : '$phase · $bytes';
}

String? _bytesLabel(AppLocalizations l10n, Transfer transfer) {
  if (!transfer.phase.isMeasured) {
    return null;
  }
  final transferred = formatFileSize(transfer.transferredBytes);
  final total = transfer.totalBytes;
  if (total == null || total <= 0) {
    return transfer.transferredBytes > 0 ? transferred : null;
  }
  return l10n.transferBytesOfTotal(transferred, formatFileSize(total));
}

/// A bar that fills while the size is known and runs indeterminately
/// otherwise, e.g. while encrypting or when the server sent no length.
class TransferProgressBar extends StatelessWidget {
  final Transfer transfer;
  final Color? color;
  final Color? backgroundColor;

  const TransferProgressBar({
    super.key,
    required this.transfer,
    this.color,
    this.backgroundColor,
  });

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(2),
      child: LinearProgressIndicator(
        value: transfer.fraction,
        minHeight: 3,
        color: color,
        backgroundColor: backgroundColor,
      ),
    );
  }
}

/// Retry once the transfer failed or was cancelled, cancel while it runs,
/// and nothing when neither applies.
class TransferActionButton extends StatelessWidget {
  final Transfer transfer;
  final VoidCallback onCancel;
  final VoidCallback onRetry;
  final Color? color;

  const TransferActionButton({
    super.key,
    required this.transfer,
    required this.onCancel,
    required this.onRetry,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (transfer.canRetry && !transfer.isActive) {
      return IconButton(
        key: const ValueKey('transfer-retry'),
        tooltip: l10n.transferRetry,
        visualDensity: VisualDensity.compact,
        color: color,
        icon: const Icon(Icons.refresh),
        onPressed: onRetry,
      );
    }
    if (transfer.canCancel) {
      return IconButton(
        key: const ValueKey('transfer-cancel'),
        tooltip: l10n.transferCancel,
        visualDensity: VisualDensity.compact,
        color: color,
        icon: const Icon(Icons.close),
        onPressed: onCancel,
      );
    }
    return const SizedBox.shrink();
  }
}
