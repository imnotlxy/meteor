import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/native/hub.dart';

/// Explains why some messages in the room stay undecryptable after trying to
/// fetch their keys from key backup, and offers the one action that can help:
/// a retry for transient failures, or Encryption settings when this device
/// has no access to the backup. Keys missing from the backup cannot be
/// recovered, so that case only offers to dismiss.
class KeyDownloadBanner extends StatelessWidget {
  const KeyDownloadBanner({
    super.key,
    required this.result,
    required this.isRetrying,
    required this.onRetry,
    required this.onOpenEncryptionSettings,
    required this.onDismiss,
  });

  final RoomKeyDownload result;
  final bool isRetrying;
  final VoidCallback onRetry;
  final VoidCallback onOpenEncryptionSettings;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final details = result.details;
    final showDetails =
        details != null &&
        (AppSettingsScope.maybeOf(context)?.showMoreErrorMessages ?? false);
    final bodyStyle = textTheme.bodySmall?.copyWith(
      color: colorScheme.onErrorContainer,
    );

    final actionStyle = TextButton.styleFrom(
      foregroundColor: colorScheme.onErrorContainer,
    );

    return Material(
      color: colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 4, 8),
        child: Row(
          children: [
            Icon(Icons.key_off_outlined, color: colorScheme.onErrorContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.chatRoomUndecryptableTitle,
                    style: textTheme.titleSmall?.copyWith(
                      color: colorScheme.onErrorContainer,
                    ),
                  ),
                  Text(describeKeyDownload(l10n, result), style: bodyStyle),
                  if (showDetails) Text(details, style: bodyStyle),
                ],
              ),
            ),
            switch (result.status) {
              RoomKeyDownloadStatus.backupUnavailable => TextButton(
                style: actionStyle,
                onPressed: onOpenEncryptionSettings,
                child: Text(l10n.settingsEncryption),
              ),
              RoomKeyDownloadStatus.failed => TextButton(
                style: actionStyle,
                onPressed: isRetrying ? null : onRetry,
                child: isRetrying
                    ? SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: colorScheme.onErrorContainer,
                        ),
                      )
                    : Text(l10n.retry),
              ),
              RoomKeyDownloadStatus.keysNotInBackup ||
              RoomKeyDownloadStatus.complete => const SizedBox.shrink(),
            },
            IconButton(
              tooltip: l10n.chatRoomDismiss,
              icon: const Icon(Icons.close),
              color: colorScheme.onErrorContainer,
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

String describeKeyDownload(AppLocalizations l10n, RoomKeyDownload result) {
  return switch (result.status) {
    RoomKeyDownloadStatus.backupUnavailable =>
      l10n.chatRoomKeyBackupUnavailable,
    RoomKeyDownloadStatus.keysNotInBackup => l10n.chatRoomKeysNotInBackup,
    RoomKeyDownloadStatus.failed ||
    RoomKeyDownloadStatus.complete => hubErrorCodeMessage(
      l10n,
      l10n.chatRoomKeyDownloadFailed,
      result.errorCode,
    ),
  };
}
