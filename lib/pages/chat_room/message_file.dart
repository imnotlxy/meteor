part of 'chat_room_page.dart';

const MethodChannel _fileExporterChannel = MethodChannel(
  'meteor/file_exporter',
);
Future<void> _fileExportQueue = Future<void>.value();
int _nextFileTransferRequestIdValue = 1;

Future<bool> _exportDownloadedFile({
  required String sourcePath,
  required String fileName,
  required String mimeType,
}) {
  final completer = Completer<bool>();
  _fileExportQueue = _fileExportQueue.catchError((_) {}).then((_) async {
    try {
      final saved =
          await _fileExporterChannel.invokeMethod<bool>('exportFile', {
            'sourcePath': sourcePath,
            'fileName': fileName,
            'mimeType': mimeType,
          }) ??
          false;
      completer.complete(saved);
    } catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
    }
  });
  return completer.future;
}

int _nextFileTransferRequestId() {
  final requestId = _nextFileTransferRequestIdValue;
  _nextFileTransferRequestIdValue =
      (_nextFileTransferRequestIdValue % 0xffffffff) + 1;
  return requestId;
}

extension _ChatRoomFileSending on _ChatRoomPageState {
  Future<bool> _showFileSendConfirmation({
    required file_selector.XFile file,
    required int size,
    required String? replyToEventId,
    required String? replyingToName,
  }) async {
    final content = _FileSendConfirmation(
      roomId: widget.roomId,
      threadRootEventId: widget.threadRootEventId,
      file: file,
      size: size,
      replyToEventId: replyToEventId,
      replyingToName: replyingToName,
    );
    final isMobile = switch (defaultTargetPlatform) {
      TargetPlatform.android || TargetPlatform.iOS => true,
      _ => false,
    };
    if (isMobile) {
      return await showModalBottomSheet<bool>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            builder: (context) => content,
          ) ??
          false;
    }
    return await showDialog<bool>(
          context: context,
          builder: (context) => Dialog(child: content),
        ) ??
        false;
  }
}

class _FileSendConfirmation extends StatefulWidget {
  final String roomId;
  final String? threadRootEventId;
  final file_selector.XFile file;
  final int size;
  final String? replyToEventId;
  final String? replyingToName;

  const _FileSendConfirmation({
    required this.roomId,
    required this.threadRootEventId,
    required this.file,
    required this.size,
    required this.replyToEventId,
    required this.replyingToName,
  });

  @override
  State<_FileSendConfirmation> createState() => _FileSendConfirmationState();
}

class _FileSendConfirmationState extends State<_FileSendConfirmation> {
  bool _isSending = false;
  String? _error;

  String get _fileName => _safeFileName(widget.file.name);
  String get _mimeType => _fileMimeType(widget.file, _fileName);
  bool get _canSend => widget.size > 0 && !_isSending;

  Future<void> _send() async {
    if (!_canSend) {
      return;
    }
    setState(() {
      _isSending = true;
      _error = null;
    });
    try {
      await Hub.sendFile(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        fileName: _fileName,
        mimeType: _mimeType,
        sourcePath: widget.file.path,
        fileSize: widget.size,
        replyToEventId: widget.replyToEventId,
      );
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } on HubException catch (error) {
      if (mounted) {
        setState(() {
          _isSending = false;
          _error = hubErrorMessage(
            context.l10n,
            context.l10n.messageFileSendFailed,
            error,
          );
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _isSending = false;
          _error = context.l10n.messageFileSendFailed;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final sizeError = widget.size == 0 ? l10n.messageFileEmpty : null;

    return PopScope(
      canPop: !_isSending,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            24,
            22,
            24,
            18 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.messageFileSendTitle,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 20),
              _FileSummary(
                fileName: _fileName,
                mimeType: _mimeType,
                size: widget.size,
                foreground: colorScheme.onSurface,
                secondary: colorScheme.onSurfaceVariant,
                iconBackground: colorScheme.primaryContainer,
                iconForeground: colorScheme.onPrimaryContainer,
              ),
              if (widget.replyingToName case final replyingToName?) ...[
                const SizedBox(height: 16),
                Row(
                  children: [
                    Icon(
                      Icons.reply_rounded,
                      size: 18,
                      color: colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(l10n.messageFileReplyingTo(replyingToName)),
                    ),
                  ],
                ),
              ],
              if (_isSending) ...[
                const SizedBox(height: 18),
                const LinearProgressIndicator(),
                const SizedBox(height: 8),
                Text(
                  l10n.messageFileSending(_fileName),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
              if (_error ?? sizeError case final error?) ...[
                const SizedBox(height: 16),
                Text(error, style: TextStyle(color: colorScheme.error)),
              ],
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _isSending
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(l10n.cancel),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _canSend ? _send : null,
                    icon: const Icon(Icons.send_outlined),
                    label: Text(
                      _error == null ? l10n.messageFileSend : l10n.retry,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FileMessageContent extends StatefulWidget {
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
  State<_FileMessageContent> createState() => _FileMessageContentState();
}

enum _FileDownloadStatus { idle, choosingLocation, downloading, saved, failed }

/// Saves one message attachment: desktop asks where to put it, mobile
/// downloads to a temporary file and hands it to the platform exporter.
/// Shared by file bubbles and videos in the room media grid.
class _MessageFileDownload extends ChangeNotifier {
  final String roomId;
  final String source;
  final String fileName;
  final String mimeType;

  _FileDownloadStatus _status = _FileDownloadStatus.idle;
  int? _requestId;
  String? _savePath;
  bool _usesTemporaryDownload = false;
  String? _error;
  bool _isDisposed = false;

  _MessageFileDownload({
    required this.roomId,
    required this.source,
    required String? fileName,
    required String? mimeType,
  }) : fileName = _safeFileName(fileName),
       mimeType = mimeType ?? 'application/octet-stream';

  _FileDownloadStatus get status => _status;

  bool get isBusy =>
      _status == _FileDownloadStatus.choosingLocation ||
      _status == _FileDownloadStatus.downloading;

  /// Why the last attempt failed, worded for the user.
  String? get error => _error;

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }

  void _update(_FileDownloadStatus status, {String? error}) {
    if (_isDisposed) {
      return;
    }
    _status = status;
    _error = error;
    notifyListeners();
  }

  Future<void> start(BuildContext context) async {
    if (isBusy) {
      return;
    }
    _update(_FileDownloadStatus.choosingLocation);
    try {
      final requestId = _nextFileTransferRequestId();
      final isMobile = switch (defaultTargetPlatform) {
        TargetPlatform.android || TargetPlatform.iOS => true,
        _ => false,
      };
      String destinationPath;
      if (isMobile) {
        final temporaryDirectory = await getTemporaryDirectory();
        final downloadDirectory = Directory(
          '${temporaryDirectory.path}${Platform.pathSeparator}meteor-downloads',
        );
        await downloadDirectory.create(recursive: true);
        final requestDirectory = Directory(
          '${downloadDirectory.path}${Platform.pathSeparator}$requestId',
        );
        await requestDirectory.create();
        destinationPath =
            '${requestDirectory.path}${Platform.pathSeparator}$fileName';
      } else {
        if (!context.mounted) {
          return;
        }
        final location = await file_selector.getSaveLocation(
          suggestedName: fileName,
          confirmButtonText: context.l10n.save,
          canCreateDirectories: true,
        );
        if (!context.mounted) {
          return;
        }
        if (location == null) {
          _update(_FileDownloadStatus.idle);
          return;
        }
        destinationPath = location.path;
      }
      if (!context.mounted) {
        return;
      }
      _requestId = requestId;
      _savePath = destinationPath;
      _usesTemporaryDownload = isMobile;
      _update(_FileDownloadStatus.downloading);
      HubException? downloadError;
      try {
        await Hub.saveMessageFile(
          roomId: roomId,
          fileSource: source,
          destinationPath: destinationPath,
          fileName: fileName,
          mimeType: mimeType,
        );
      } on HubException catch (error) {
        downloadError = error;
      }
      if (!context.mounted) {
        return;
      }
      await _handleDownloadResult(
        context,
        requestId: requestId,
        path: destinationPath,
        error: downloadError,
      );
    } catch (error) {
      if (context.mounted) {
        _update(
          _FileDownloadStatus.failed,
          error: context.l10n.messageFileChooseLocationFailed,
        );
      }
    }
  }

  Future<void> _handleDownloadResult(
    BuildContext context, {
    required int requestId,
    required String path,
    required HubException? error,
  }) async {
    if (_isDisposed || requestId != _requestId || path != _savePath) {
      return;
    }
    if (error != null) {
      _update(
        _FileDownloadStatus.failed,
        error: hubErrorMessage(
          context.l10n,
          context.l10n.messageFileSaveFailed,
          error,
        ),
      );
      await _deleteTemporaryDownload(path);
      return;
    }

    final failedMessage = context.l10n.messageFileSaveFailed;
    try {
      var saved = true;
      if (_usesTemporaryDownload) {
        saved = await _exportDownloadedFile(
          sourcePath: path,
          fileName: fileName,
          mimeType: mimeType,
        );
      }
      _update(saved ? _FileDownloadStatus.saved : _FileDownloadStatus.idle);
      if (saved && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              _usesTemporaryDownload
                  ? context.l10n.messageFileSaved
                  : context.l10n.messageFileSavedTo(path),
            ),
          ),
        );
      }
    } catch (error) {
      _update(_FileDownloadStatus.failed, error: failedMessage);
    } finally {
      await _deleteTemporaryDownload(path);
    }
  }

  Future<void> _deleteTemporaryDownload(String path) async {
    if (!_usesTemporaryDownload) {
      return;
    }
    try {
      final temporaryFile = File(path);
      if (await temporaryFile.exists()) {
        await temporaryFile.delete();
      }
      if (await temporaryFile.parent.exists()) {
        await temporaryFile.parent.delete();
      }
    } catch (_) {}
  }
}

class _FileMessageContentState extends State<_FileMessageContent> {
  _MessageFileDownload? _download;

  @override
  void initState() {
    super.initState();
    _syncDownload();
  }

  @override
  void didUpdateWidget(covariant _FileMessageContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.message.fileSource != widget.message.fileSource) {
      _syncDownload();
    }
  }

  @override
  void dispose() {
    _download?.dispose();
    super.dispose();
  }

  void _syncDownload() {
    _download?.dispose();
    final source = widget.message.fileSource;
    _download = source == null
        ? null
        : (_MessageFileDownload(
            roomId: widget.roomId,
            source: source,
            fileName: widget.message.fileName,
            mimeType: widget.message.fileMimeType,
          )..addListener(_handleDownloadChanged));
  }

  void _handleDownloadChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isMe = widget.message.isMe;
    final foreground = isMe ? colorScheme.onPrimary : colorScheme.onSurface;
    final secondary = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.76)
        : colorScheme.onSurfaceVariant;
    final iconBackground = isMe
        ? colorScheme.onPrimary.withValues(alpha: 0.14)
        : colorScheme.primaryContainer;
    final iconForeground = isMe
        ? colorScheme.onPrimary
        : colorScheme.onPrimaryContainer;
    final fileName = _safeFileName(widget.message.fileName);
    final l10n = context.l10n;
    final download = _download;
    final status = download?.status ?? _FileDownloadStatus.idle;
    final statusLabel = switch (status) {
      _FileDownloadStatus.choosingLocation => l10n.messageFileChoosingLocation,
      _FileDownloadStatus.downloading => l10n.messageFileDownloading,
      _FileDownloadStatus.saved => l10n.messageFileSavedStatus,
      _FileDownloadStatus.failed => l10n.messageFileTapToRetry,
      _FileDownloadStatus.idle => null,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          button: true,
          label: l10n.messageFileDownload(fileName),
          child: Tooltip(
            message: download?.error ?? fileName,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: InkWell(
                onTap: download == null ? null : () => download.start(context),
                borderRadius: BorderRadius.circular(10),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Expanded(
                        child: _FileSummary(
                          fileName: fileName,
                          mimeType: widget.message.fileMimeType,
                          size: widget.message.fileSize,
                          foreground: foreground,
                          secondary: secondary,
                          iconBackground: iconBackground,
                          iconForeground: iconForeground,
                          subtitleOverride: statusLabel,
                        ),
                      ),
                      const SizedBox(width: 10),
                      _FileDownloadAction(status: status, color: foreground),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (widget.message.body.isNotEmpty) ...[
          const SizedBox(height: 8),
          _MessageText(
            text: widget.message.body,
            formattedText: widget.message.formattedBody,
            style: widget.bodyStyle,
            onMentionTap: widget.onMentionTap,
            mentionColor: widget.mentionColor,
            linkColor: widget.linkColor,
            selectable: true,
            trailingInset: widget.bodyTrailingInset,
            spoilerScope: _textSpoilerScope(widget.message),
          ),
        ],
      ],
    );
  }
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

  const _FileSummary({
    required this.fileName,
    required this.mimeType,
    required this.size,
    required this.foreground,
    required this.secondary,
    required this.iconBackground,
    required this.iconForeground,
    this.subtitleOverride,
  });

  @override
  Widget build(BuildContext context) {
    final typeLabel = _fileTypeLabel(context.l10n, fileName, mimeType);
    final subtitle =
        subtitleOverride ??
        (size == null ? typeLabel : '$typeLabel · ${_formatFileSize(size!)}');
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: iconBackground,
            borderRadius: BorderRadius.circular(10),
          ),
          alignment: Alignment.center,
          child: Icon(_fileTypeIcon(fileName, mimeType), color: iconForeground),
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
  final _FileDownloadStatus status;
  final Color color;

  const _FileDownloadAction({required this.status, required this.color});

  @override
  Widget build(BuildContext context) {
    return switch (status) {
      _FileDownloadStatus.choosingLocation ||
      _FileDownloadStatus.downloading => SizedBox.square(
        dimension: 22,
        child: CircularProgressIndicator(strokeWidth: 2, color: color),
      ),
      _FileDownloadStatus.saved => Icon(
        Icons.check_circle_outline,
        color: color,
      ),
      _FileDownloadStatus.failed => Icon(Icons.error_outline, color: color),
      _FileDownloadStatus.idle => Icon(Icons.download_outlined, color: color),
    };
  }
}

String _safeFileName(String? value) {
  final candidate = (value ?? '').trim().replaceAll(
    RegExp(r'[\\/:*?"<>|\x00-\x1f]'),
    '_',
  );
  if (candidate.isEmpty || candidate == '.' || candidate == '..') {
    return 'attachment';
  }
  return candidate.length <= 180
      ? candidate
      : candidate.substring(candidate.length - 180);
}

String _fileMimeType(file_selector.XFile file, String fileName) {
  final provided = file.mimeType?.trim();
  if (provided != null && provided.isNotEmpty) {
    return provided;
  }
  return switch (_fileExtension(fileName)) {
    'pdf' => 'application/pdf',
    'zip' => 'application/zip',
    'json' => 'application/json',
    'txt' || 'md' || 'csv' => 'text/plain',
    'doc' => 'application/msword',
    'docx' =>
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls' => 'application/vnd.ms-excel',
    'xlsx' =>
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt' => 'application/vnd.ms-powerpoint',
    'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    _ => 'application/octet-stream',
  };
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

String _formatFileSize(int bytes) {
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
