part of 'chat_room_page.dart';

/// Adds attachments to a chat room: picked, dropped or pasted ones are
/// previewed in a sheet and sent from there, each as a message of its own.
mixin _ChatRoomAttachments on State<ChatRoomPage> {
  bool _isPreparingAttachments = false;
  bool _isPreviewingAttachments = false;

  /// The last attempt to add attachments, if it failed. Shown above the
  /// composer, where it happened, with a way to try it again.
  _AttachmentFailure? _attachmentFailure;

  ChatMessage? get _replyingToMessage;
  ChatMessage? get _editingMessage;
  void _returnToLive();
  void _endReplyAfterSending(String? replyToEventId);

  bool get _isReplaced;

  bool get _canAddAttachments =>
      !_isReplaced &&
      _editingMessage == null &&
      !_isPreparingAttachments &&
      !_isPreviewingAttachments;

  Future<void> _pickMedia() {
    final filterLabel = context.l10n.composeAttachMedia;
    return _addAttachments(() async {
      final picked = await widget.mediaPicker.pickMedia(
        filterLabel: filterLabel,
      );
      return [for (final media in picked) await _inspectMedia(media)];
    });
  }

  Future<void> _captureMedia() => _addAttachments(() async {
    final media = await widget.mediaPicker.captureMedia();
    return [if (media != null) await _inspectMedia(media)];
  });

  Future<void> _takePhoto() => _addAttachments(() async {
    final photo = await widget.mediaPicker.takePhoto();
    return [if (photo != null) await _inspectMedia(photo)];
  });

  Future<void> _recordVideo() => _addAttachments(() async {
    final video = await widget.mediaPicker.recordVideo();
    return [if (video != null) await _inspectMedia(video)];
  });

  Future<PendingAttachment> _inspectMedia(PickedMedia media) =>
      inspectAttachmentPath(media.path, mimeType: media.mimeType);

  Future<void> _pickAndSendFile() => _addAttachments(() async {
    final files = await file_selector.openFiles();
    return [
      for (final file in files)
        await inspectAttachmentPath(file.path, mimeType: file.mimeType),
    ];
  });

  void _dropAttachments(TransferredFiles files) {
    if (!_canAddAttachments) {
      return;
    }
    unawaited(_addAttachments(() => inspectTransferredFiles(files)));
  }

  /// Takes a paste in the composer when the clipboard holds an image or
  /// copied files; with only text there, the composer pastes as usual.
  Future<bool> _pasteAttachments() async {
    if (!_canAddAttachments) {
      return false;
    }
    final clipboard = await AttachmentTransfer.instance.readClipboard();
    if (!mounted) {
      return true;
    }
    switch (clipboard) {
      case ClipboardText():
        return false;
      // Copied files only count when they name local files or a portal key;
      // a copied web link is text.
      case ClipboardFiles(:final files)
          when resolveTransferPaths(files).isEmpty:
        return false;
      case ClipboardImageFailure(:final error):
        setState(() {
          _attachmentFailure = _AttachmentFailure(
            _clipboardImageErrorText(context.l10n, error),
            retry: () {
              _dismissAttachmentFailure();
              unawaited(_pasteAttachments());
            },
          );
        });
      case ClipboardImage(:final bytes, :final mimeType):
        unawaited(
          _addAttachments(
            () async => [
              PendingAttachment(
                name: _pastedImageFileName(mimeType),
                mimeType: mimeType,
                data: AttachmentBytes(bytes),
              ),
            ],
          ),
        );
      case ClipboardFiles(:final files):
        unawaited(_addAttachments(() => inspectTransferredFiles(files)));
    }
    return true;
  }

  void _dismissAttachmentFailure() {
    setState(() {
      _attachmentFailure = null;
    });
  }

  String _pastedImageFileName(String mimeType) {
    final extension = switch (mimeType) {
      'image/jpeg' => 'jpg',
      final type => type.split('/').last,
    };
    final timestamp = DateFormat('yyyyMMdd-HHmmss').format(DateTime.now());
    return 'pasted-$timestamp.$extension';
  }

  /// Collects attachments from one source and previews them. Cancelling a
  /// picker or the preview leaves the composer as it was.
  Future<void> _addAttachments(
    Future<List<PendingAttachment>> Function() collect,
  ) async {
    if (!_canAddAttachments) {
      return;
    }
    setState(() {
      _isPreparingAttachments = true;
      _attachmentFailure = null;
    });
    List<PendingAttachment> attachments;
    try {
      attachments = await collect();
    } catch (error) {
      if (mounted) {
        setState(() {
          _attachmentFailure = _AttachmentFailure(
            error is NoCameraAppException
                ? context.l10n.composeNoCameraApp
                : context.l10n.attachmentAddFailed,
            retry: () => unawaited(_addAttachments(collect)),
          );
        });
      }
      return;
    } finally {
      if (mounted) {
        setState(() {
          _isPreparingAttachments = false;
        });
      }
    }
    if (!mounted || attachments.isEmpty || _editingMessage != null) {
      return;
    }
    await _previewAttachments(attachments);
  }

  Future<void> _previewAttachments(List<PendingAttachment> attachments) async {
    final replyingTo = _replyingToMessage;
    final replyToEventId = replyingTo?.eventId;
    var sentAny = false;
    setState(() {
      _isPreviewingAttachments = true;
    });
    try {
      await _showAttachmentSheet(
        context,
        _AttachmentSendSheet(
          attachments: attachments,
          replyingToName: replyingTo?.senderName,
          onSend:
              (
                attachment, {
                required caption,
                required isSpoiler,
                required video,
              }) async {
                await _sendAttachment(
                  attachment,
                  caption: caption,
                  isSpoiler: isSpoiler,
                  replyToEventId: replyToEventId,
                  video: video,
                );
                sentAny = true;
              },
          onEditImage: _editAttachmentImage,
          readVideoMetadata: widget.readVideoMetadata,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isPreviewingAttachments = false;
        });
      }
    }
    if (!mounted || !sentAny) {
      return;
    }
    _returnToLive();
    _endReplyAfterSending(replyToEventId);
  }

  /// Returns once the attachment waits in the room's send queue; upload
  /// failures after that show on its local echo, where it can be retried.
  Future<void> _sendAttachment(
    PendingAttachment attachment, {
    required String? caption,
    required bool isSpoiler,
    required String? replyToEventId,
    required VideoMetadata? video,
  }) async {
    final data = attachment.data;
    if (attachment.isImage) {
      final size = switch ((attachment.width, attachment.height)) {
        (final width?, final height?) => Size(
          width.toDouble(),
          height.toDouble(),
        ),
        _ => switch (data) {
          AttachmentFile(:final path) => await _decodeImageFileSize(path),
          AttachmentBytes(:final bytes) => await _decodeImageSize(bytes),
        },
      };
      await Hub.sendImage(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        fileName: attachment.name,
        mimeType: attachment.mimeType,
        sourcePath: data is AttachmentFile ? data.path : null,
        bytes: data is AttachmentBytes ? data.bytes : null,
        width: size?.width.round() ?? 0,
        height: size?.height.round() ?? 0,
        replyToEventId: replyToEventId,
        isSpoiler: isSpoiler,
        caption: caption,
      );
      return;
    }
    switch (data) {
      case AttachmentFile(:final path, :final size) when attachment.isVideo:
        // One the platform could not read still goes out, only without a size
        // or still frame for the timeline to show before it is played.
        await Hub.sendVideo(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          fileName: attachment.name,
          mimeType: attachment.mimeType,
          sourcePath: path,
          fileSize: size,
          width: video?.width ?? 0,
          height: video?.height ?? 0,
          duration: video?.duration,
          thumbnail: video?.thumbnail,
          caption: caption,
          replyToEventId: replyToEventId,
        );
      case AttachmentFile(:final path, :final size):
        await Hub.sendFile(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          fileName: attachment.name,
          mimeType: attachment.mimeType,
          sourcePath: path,
          fileSize: size,
          caption: caption,
          replyToEventId: replyToEventId,
        );
      case AttachmentBytes():
        throw ArgumentError.value(
          attachment.mimeType,
          'attachment',
          'only images are sent from memory',
        );
    }
  }

  Future<PendingAttachment?> _editAttachmentImage(
    PendingAttachment attachment, {
    required bool Function() isStillWanted,
  }) async {
    final Uint8List bytes;
    try {
      bytes = switch (attachment.data) {
        AttachmentFile(:final path) => await File(path).readAsBytes(),
        AttachmentBytes(:final bytes) => bytes,
      };
    } on FileSystemException {
      return null;
    }
    if (!mounted || !isStillWanted()) {
      return null;
    }
    // The preview is a dialog on the root navigator; the editor goes above it.
    final result = await Navigator.of(context, rootNavigator: true)
        .push<_ImageEditorResult>(
          MaterialPageRoute(
            builder: (context) => _ImageEditorPage(
              bytes: bytes,
              entryPoint: _ImageEditorEntryPoint.attachment,
            ),
          ),
        );
    if (result == null || result.action != _ImageEditorAction.apply) {
      return null;
    }
    return PendingAttachment(
      name: _editedImageFileName(attachment.name),
      mimeType: 'image/png',
      data: AttachmentBytes(result.bytes),
      width: result.width,
      height: result.height,
    );
  }

  Future<Size?> _decodeImageSize(Uint8List bytes) async =>
      _readImageSize(await ui.ImmutableBuffer.fromUint8List(bytes));

  /// Reads the file into an engine buffer instead of the Dart heap, so a batch
  /// of photos is never held in Dart memory just to learn their dimensions.
  Future<Size?> _decodeImageFileSize(String path) async {
    final ui.ImmutableBuffer buffer;
    try {
      buffer = await ui.ImmutableBuffer.fromFilePath(path);
    } catch (_) {
      return null;
    }
    return _readImageSize(buffer);
  }

  Future<Size?> _readImageSize(ui.ImmutableBuffer buffer) async {
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        return Size(descriptor.width.toDouble(), descriptor.height.toDouble());
      } finally {
        descriptor.dispose();
      }
    } catch (_) {
      return null;
    } finally {
      buffer.dispose();
    }
  }

  String _editedImageFileName(String fileName) {
    final dotIndex = fileName.lastIndexOf('.');
    final baseName = dotIndex <= 0 ? fileName : fileName.substring(0, dotIndex);
    return '${baseName}_edited.png';
  }
}
