/// Download actions and status of files in messages.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/widgets/transfer_progress.dart';

String? fileDownloadStatusLabel(AppLocalizations l10n, FileDownload download) {
  return switch (download.stage) {
    FileDownloadStage.idle => null,
    FileDownloadStage.choosingLocation => l10n.messageFileChoosingLocation,
    FileDownloadStage.notSaved => l10n.messageFileSaveCancelled,
    FileDownloadStage.locationFailed => l10n.messageFileChooseLocationFailed,
    FileDownloadStage.startFailed ||
    FileDownloadStage.exportFailed => l10n.messageFileSaveFailed,
    FileDownloadStage.exporting => l10n.messageFileExporting,
    FileDownloadStage.exported => l10n.transferSaved,
    FileDownloadStage.transferring => switch (download.transfer) {
      final transfer? => transferStatusLabel(l10n, transfer),
      null => null,
    },
  };
}

class FileDownloadAction extends StatelessWidget {
  final FileDownload? download;
  final Color color;

  /// Makes the action a button of its own, for media whose own tap plays it.
  final VoidCallback? onStart;

  const FileDownloadAction({
    super.key,
    required this.download,
    required this.color,
    this.onStart,
  });

  @override
  Widget build(BuildContext context) {
    final download = this.download;
    if (download == null) {
      return const SizedBox.shrink();
    }
    if (download.transfer case final transfer?
        when transfer.canCancel || transfer.canRetry) {
      return TransferActionButton(
        transfer: transfer,
        color: color,
        onCancel: () => unawaited(download.cancel()),
        onRetry: () => unawaited(download.retry()),
      );
    }
    final Widget indicator = switch (download.stage) {
      _ when download.isBusy => SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2, color: color),
      ),
      _ when download.isSaved => Icon(Icons.check_circle_outline, color: color),
      FileDownloadStage.locationFailed ||
      FileDownloadStage.startFailed ||
      FileDownloadStage.exportFailed => Icon(Icons.error_outline, color: color),
      _ => Icon(Icons.download_outlined, color: color),
    };
    final onStart = this.onStart;
    if (onStart == null) {
      return Padding(padding: const EdgeInsets.all(8), child: indicator);
    }
    return IconButton(
      tooltip: context.l10n.messageFileDownload(download.fileName),
      onPressed: download.isBusy ? null : onStart,
      icon: indicator,
    );
  }
}

/// The download action of an audio or video message, which saves the file
/// the way file messages do, whether or not it can be played.
class MediaDownloadButton extends StatelessWidget {
  final String roomId;
  final String source;
  final String? fileName;
  final String? mimeType;
  final int? size;
  final Color color;

  const MediaDownloadButton({
    super.key,
    required this.roomId,
    required this.source,
    required this.fileName,
    required this.mimeType,
    required this.size,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final download = FileDownloads.instance.of(
      roomId: roomId,
      source: source,
      fileName: fileName,
      mimeType: mimeType,
      declaredSize: size,
    );
    return ListenableBuilder(
      listenable: download,
      builder: (context, _) => FileDownloadAction(
        download: download,
        color: color,
        onStart: () =>
            unawaited(download.start(confirmButtonText: context.l10n.save)),
      ),
    );
  }
}
