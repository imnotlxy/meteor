/// Download actions and status of files in messages.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_switcher.dart';
import 'package:meteor/widgets/transfer_progress.dart';
import 'package:meteor/services/account_scope.dart';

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
    final (kind, action) = _action(context, download);
    return MotionSwitcher(
      duration: Motion.of(context).short4,
      hiddenScale: 0,
      child: KeyedSubtree(key: ValueKey(kind), child: action),
    );
  }

  (_ActionKind, Widget) _action(BuildContext context, FileDownload download) {
    if (download.transfer case final transfer?
        when transfer.canCancel || transfer.canRetry) {
      return (
        transfer.canRetry && !transfer.isActive
            ? _ActionKind.retry
            : _ActionKind.cancel,
        TransferActionButton(
          transfer: transfer,
          color: color,
          onCancel: () => unawaited(download.cancel()),
          onRetry: () => unawaited(download.retry()),
        ),
      );
    }
    final (kind, indicator) = switch (download.stage) {
      _ when download.isBusy => (
        _ActionKind.busy,
        SizedBox.square(
          dimension: 20,
          child: CircularProgressIndicator(strokeWidth: 2, color: color),
        ),
      ),
      _ when download.isSaved => (
        _ActionKind.saved,
        Icon(Icons.check_circle_outline, color: color),
      ),
      FileDownloadStage.locationFailed ||
      FileDownloadStage.startFailed ||
      FileDownloadStage.exportFailed => (
        _ActionKind.failed,
        Icon(Icons.error_outline, color: color),
      ),
      _ => (_ActionKind.start, Icon(Icons.download_outlined, color: color)),
    };
    final onStart = this.onStart;
    if (onStart == null) {
      return (
        kind,
        Padding(padding: const EdgeInsets.all(8), child: indicator),
      );
    }
    return (
      kind,
      IconButton(
        tooltip: context.l10n.messageFileDownload(download.fileName),
        onPressed: download.isBusy ? null : onStart,
        icon: indicator,
      ),
    );
  }
}

/// What the action shows, which changes with a swap rather than in place.
enum _ActionKind { start, busy, cancel, retry, saved, failed }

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
    final download = context.account.downloads.of(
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

/// What saving an image names the file; stickers have only a description,
/// and some clients send a caption where the file name belongs.
String imageSaveFileName({
  required String? fileName,
  required String? mimeType,
  bool isSticker = false,
}) {
  final extension = switch (mimeType) {
    'image/png' => 'png',
    'image/jpeg' => 'jpg',
    'image/gif' => 'gif',
    'image/webp' => 'webp',
    'image/bmp' => 'bmp',
    'image/avif' => 'avif',
    _ => null,
  };
  final name = fileName?.trim().replaceAll(RegExp(r'\s+'), ' ');
  final base = name == null || name.isEmpty
      ? (isSticker ? 'sticker' : 'image')
      : name;
  if (extension == null || fileExtension(base).isNotEmpty) {
    return base;
  }
  return '$base.$extension';
}

String fileExtension(String fileName) {
  final dot = fileName.lastIndexOf('.');
  return dot <= 0 || dot == fileName.length - 1
      ? ''
      : fileName.substring(dot + 1).toLowerCase();
}
