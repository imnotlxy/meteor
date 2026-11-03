part of 'chat_room_page.dart';

class _FileMessageContent extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final TextStyle bodyStyle;
  final ValueChanged<String> onMentionTap;
  final Color mentionColor;
  final Color? linkColor;
  final double? bodyTrailingInset;

  const _FileMessageContent({
    required this.roomId,
    required this.message,
    required this.bodyStyle,
    required this.onMentionTap,
    required this.mentionColor,
    this.linkColor,
    this.bodyTrailingInset,
  });

  @override
  Widget build(BuildContext context) {
    final source = message.fileSource;
    final download = source == null
        ? null
        : FileDownloads.instance.of(
            roomId: roomId,
            source: source,
            fileName: message.fileName,
            mimeType: message.fileMimeType,
            declaredSize: message.fileSize,
          );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (download == null)
          _FileDownloadRow(message: message, download: null)
        else
          ListenableBuilder(
            listenable: download,
            builder: (context, _) =>
                _FileDownloadRow(message: message, download: download),
          ),
        if (message.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          _MessageText(
            text: message.body,
            formattedText: message.formattedBody,
            style: bodyStyle,
            onMentionTap: onMentionTap,
            mentionColor: mentionColor,
            linkColor: linkColor,
            selectable: true,
            trailingInset: bodyTrailingInset,
            spoilerScope: _textSpoilerScope(message),
            detailsScope: _MessageDetailsScope.of(roomId, message),
            quotableMessageId: message.id,
          ),
        ],
      ],
    );
  }
}

/// The file's name and size, or how saving it goes, with the matching
/// action: download, cancel, retry.
class _FileDownloadRow extends StatelessWidget {
  final ChatMessage message;
  final FileDownload? download;

  const _FileDownloadRow({required this.message, required this.download});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMe = message.isMe;
    final foreground = isMe ? colorScheme.onPrimary : colorScheme.onSurface;
    final secondary = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.76)
        : colorScheme.onSurfaceVariant;
    final fileName = safeFileName(message.fileName);
    final l10n = context.l10n;
    final download = this.download;
    final transfer = download?.transfer;
    final showsProgress = transfer != null && transfer.isActive;

    return Semantics(
      button: true,
      label: l10n.messageFileDownload(fileName),
      child: Tooltip(
        message: fileName,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: InkWell(
            onTap: download == null || download.isBusy
                ? null
                : () => download.start(confirmButtonText: l10n.save),
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Expanded(
                        child: _FileSummary(
                          fileName: fileName,
                          mimeType: message.fileMimeType,
                          size: message.fileSize,
                          foreground: foreground,
                          secondary: secondary,
                          iconBackground: isMe
                              ? colorScheme.onPrimary.withValues(alpha: 0.14)
                              : colorScheme.primaryContainer,
                          iconForeground: isMe
                              ? colorScheme.onPrimary
                              : colorScheme.onPrimaryContainer,
                          subtitleOverride: download == null
                              ? null
                              : _fileDownloadStatusLabel(l10n, download),
                        ),
                      ),
                      const SizedBox(width: 6),
                      _FileDownloadAction(
                        download: download,
                        color: foreground,
                      ),
                    ],
                  ),
                  if (showsProgress) ...[
                    const SizedBox(height: 6),
                    TransferProgressBar(
                      transfer: transfer,
                      color: foreground,
                      backgroundColor: foreground.withValues(alpha: 0.2),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String? _fileDownloadStatusLabel(AppLocalizations l10n, FileDownload download) {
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

class _FileSummary extends StatelessWidget {
  final String fileName;
  final String? mimeType;
  final int? size;
  final Color foreground;
  final Color secondary;
  final Color iconBackground;
  final Color iconForeground;
  final String? subtitleOverride;

  /// Follows the type and size, e.g. a video's length.
  final String? detail;

  /// Replaces the file type icon, e.g. with an image thumbnail.
  final Widget? leading;

  const _FileSummary({
    required this.fileName,
    required this.mimeType,
    required this.size,
    required this.foreground,
    required this.secondary,
    required this.iconBackground,
    required this.iconForeground,
    this.subtitleOverride,
    this.detail,
    this.leading,
  });

  @override
  Widget build(BuildContext context) {
    final typeLabel = _fileTypeLabel(context.l10n, fileName, mimeType);
    final subtitle =
        subtitleOverride ??
        [
          typeLabel,
          if (size case final size?) formatFileSize(size),
          ?detail,
        ].join(' · ');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        leading ??
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: iconBackground,
                borderRadius: BorderRadius.circular(10),
              ),
              alignment: Alignment.center,
              child: Icon(
                _fileTypeIcon(fileName, mimeType),
                color: iconForeground,
              ),
            ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                fileName,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: foreground, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: secondary),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _FileDownloadAction extends StatelessWidget {
  final FileDownload? download;
  final Color color;

  /// Makes the action a button of its own, for media whose own tap plays it.
  final VoidCallback? onStart;

  const _FileDownloadAction({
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
class _MediaDownloadButton extends StatelessWidget {
  final String roomId;
  final String source;
  final String? fileName;
  final String? mimeType;
  final int? size;
  final Color color;

  const _MediaDownloadButton({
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
      builder: (context, _) => _FileDownloadAction(
        download: download,
        color: color,
        onStart: () =>
            unawaited(download.start(confirmButtonText: context.l10n.save)),
      ),
    );
  }
}

String _fileExtension(String fileName) {
  final dot = fileName.lastIndexOf('.');
  return dot <= 0 || dot == fileName.length - 1
      ? ''
      : fileName.substring(dot + 1).toLowerCase();
}

String _fileTypeLabel(
  AppLocalizations l10n,
  String fileName,
  String? mimeType,
) {
  final extension = _fileExtension(fileName);
  if (extension.isNotEmpty) {
    return l10n.messageFileTypeByExtension(extension.toUpperCase());
  }
  final category = mimeType?.split('/').first;
  return switch (category) {
    'text' => l10n.messageFileTypeText,
    'audio' => l10n.messageFileTypeAudio,
    'video' => l10n.messageFileTypeVideo,
    'image' => l10n.messageFileTypeImage,
    _ => l10n.messageFileTypeGeneric,
  };
}

IconData _fileTypeIcon(String fileName, String? mimeType) {
  final extension = _fileExtension(fileName);
  if (extension == 'pdf') {
    return Icons.picture_as_pdf_outlined;
  }
  if (<String>{'zip', 'rar', '7z', 'tar', 'gz'}.contains(extension)) {
    return Icons.folder_zip_outlined;
  }
  if (<String>{'doc', 'docx', 'odt', 'txt', 'md', 'rtf'}.contains(extension)) {
    return Icons.description_outlined;
  }
  if (<String>{'xls', 'xlsx', 'ods', 'csv'}.contains(extension)) {
    return Icons.table_chart_outlined;
  }
  if (<String>{'ppt', 'pptx', 'odp'}.contains(extension)) {
    return Icons.slideshow_outlined;
  }
  return switch (mimeType?.split('/').first) {
    'audio' => Icons.audio_file_outlined,
    'video' => Icons.video_file_outlined,
    'image' => Icons.image_outlined,
    _ => Icons.insert_drive_file_outlined,
  };
}

@visibleForTesting
Widget fileMessageContentForTesting({
  required String roomId,
  required ChatMessage message,
}) => _FileMessageContent(
  roomId: roomId,
  message: message,
  bodyStyle: const TextStyle(),
  onMentionTap: (_) {},
  mentionColor: const Color(0xFF000000),
);
