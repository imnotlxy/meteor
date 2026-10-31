part of 'chat_room_page.dart';

/// Gives up on what is left of preparing the attachment once
/// [cancellation] is cancelled.
typedef _AttachmentSender = Future<void> Function(
  PendingAttachment attachment, {
  required String? caption,
  required bool isSpoiler,
  required Cancellation cancellation,
});

/// Opens the editor only while [isStillWanted] holds once the image is
/// read, so a preview that went away meanwhile gets no editor of its own.
typedef _AttachmentImageEditor = Future<PendingAttachment?> Function(
  PendingAttachment attachment, {
  required bool Function() isStillWanted,
});

/// The preview every attachment passes before it is sent, whether it was
/// picked, dropped or pasted. Attachments can be removed, images edited or
/// marked as spoilers, and a caption goes with the last attachment. The
/// composer is never touched, so cancelling keeps whatever was typed there.
///
/// A failed send keeps the sheet open with the error on the attachment;
/// attachments sent before it leave the list. Cancelling while sending
/// closes the sheet and sends nothing more, including a video whose still
/// frame is still being taken, which a broken file can make take forever. While an image is being edited
/// nothing else in the sheet can change, so the edit always lands on the
/// attachment it started from.
class _AttachmentSendSheet extends StatefulWidget {
  final List<PendingAttachment> attachments;
  final String? replyingToName;
  final _AttachmentSender onSend;
  final _AttachmentImageEditor? onEditImage;

  const _AttachmentSendSheet({
    required this.attachments,
    required this.replyingToName,
    required this.onSend,
    this.onEditImage,
  });

  @override
  State<_AttachmentSendSheet> createState() => _AttachmentSendSheetState();
}

class _PreviewedAttachment {
  final int id;
  PendingAttachment attachment;
  String? sendError;

  _PreviewedAttachment(this.id, this.attachment);
}

class _AttachmentSendSheetState extends State<_AttachmentSendSheet> {
  final TextEditingController _captionController = TextEditingController();
  late final FocusNode _captionFocusNode = FocusNode(
    onKeyEvent: _handleCaptionKey,
  );
  late final List<_PreviewedAttachment> _items = [
    for (final (index, attachment) in widget.attachments.indexed)
      _PreviewedAttachment(index, attachment),
  ];
  bool _isSpoiler = false;
  bool _isSending = false;
  final Cancellation _cancellation = Cancellation();
  _PreviewedAttachment? _editing;

  bool get _isBusy => _isSending || _editing != null;
  bool get _hasUnusable => _items.any((item) => !item.attachment.isSendable);
  bool get _hasImages => _items.any((item) => item.attachment.isImage);
  bool get _canSend => _items.isNotEmpty && !_hasUnusable && !_isBusy;

  @override
  void dispose() {
    _cancellation.cancel();
    _captionController.dispose();
    _captionFocusNode.dispose();
    super.dispose();
  }

  /// Closes this sheet's own route, never one opened above it.
  void _close() {
    final route = ModalRoute.of(context);
    if (route == null) {
      return;
    }
    final navigator = Navigator.of(context);
    if (route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(route);
    }
  }

  void _cancel() {
    _cancellation.cancel();
    _close();
  }

  void _remove(_PreviewedAttachment item) {
    setState(() => _items.remove(item));
  }

  Future<void> _edit(_PreviewedAttachment item) async {
    final onEditImage = widget.onEditImage;
    if (onEditImage == null || _isBusy) {
      return;
    }
    setState(() => _editing = item);
    final PendingAttachment? edited;
    try {
      edited = await onEditImage(
        item.attachment,
        isStillWanted: () => mounted && identical(_editing, item),
      );
    } finally {
      if (mounted) {
        setState(() => _editing = null);
      }
    }
    if (mounted && edited != null) {
      setState(() {
        item.attachment = edited!;
        item.sendError = null;
      });
    }
  }

  /// Sends on the same Enter combination as the composer. The IME check
  /// mirrors the composer's: while it composes, Enter only picks a candidate.
  KeyEventResult _handleCaptionKey(FocusNode node, KeyEvent event) {
    if (_captionController.value.isImeComposing) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (event is KeyUpEvent ||
        messageEnterActionIn(context, event) != MessageEnterAction.send) {
      return KeyEventResult.ignored;
    }
    // A held send key repeats; consuming the repeats keeps them from reaching
    // the field as line breaks when the first press could not send.
    if (event is KeyDownEvent) {
      unawaited(_send());
    }
    return KeyEventResult.handled;
  }

  Future<void> _send() async {
    if (!_canSend) {
      return;
    }
    final l10n = context.l10n;
    final caption = _captionController.text.trim();
    setState(() {
      _isSending = true;
      for (final item in _items) {
        item.sendError = null;
      }
    });
    while (_items.isNotEmpty) {
      final item = _items.first;
      final attachment = item.attachment;
      final failure = attachment.isImage
          ? l10n.chatRoomSendImageFailed
          : l10n.messageFileSendFailed;
      String? error;
      try {
        await widget.onSend(
          attachment,
          caption: _items.length == 1 && caption.isNotEmpty ? caption : null,
          isSpoiler: _isSpoiler && attachment.isImage,
          cancellation: _cancellation,
        );
      } on HubException catch (exception) {
        error = hubErrorMessage(l10n, failure, exception);
      } catch (_) {
        error = failure;
      }
      if (!mounted || _cancellation.isCancelled) {
        return;
      }
      if (error != null) {
        setState(() {
          item.sendError = error;
          _isSending = false;
        });
        return;
      }
      setState(() => _items.removeAt(0));
    }
    _close();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final showsLargePreview =
        _items.length == 1 &&
        _items.single.attachment.isImage &&
        _items.single.attachment.isSendable;
    final failedSend = _items.any((item) => item.sendError != null);
    final isDesktop = isDesktopPlatform(Theme.of(context).platform);

    return PopScope(
      canPop: !_isBusy,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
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
                l10n.attachmentSendTitle(_items.length),
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (showsLargePreview) ...[
                        _AttachmentImagePreview(
                          attachment: _items.single.attachment,
                          isSpoiler: _isSpoiler,
                          size: 240,
                        ),
                        const SizedBox(height: 12),
                      ],
                      for (final item in _items)
                        _AttachmentPreviewTile(
                          key: ValueKey(item.id),
                          attachment: item.attachment,
                          sendError: item.sendError,
                          isSpoiler: _isSpoiler,
                          showThumbnail: !showsLargePreview,
                          onRemove: _isBusy ? null : () => _remove(item),
                          isEditable:
                              widget.onEditImage != null &&
                              item.attachment.isImage &&
                              item.attachment.isSendable,
                          onEdit: _isBusy ? null : () => _edit(item),
                        ),
                      if (_hasImages)
                        SwitchListTile(
                          value: _isSpoiler,
                          onChanged: _isSending
                              ? null
                              : (value) => setState(() => _isSpoiler = value),
                          secondary: const Icon(Icons.visibility_off_outlined),
                          title: Text(l10n.chatRoomMarkAsSpoiler),
                          subtitle: Text(l10n.chatRoomSpoilerDescription),
                          contentPadding: EdgeInsets.zero,
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _captionController,
                focusNode: _captionFocusNode,
                enabled: !_isSending,
                autofocus: true,
                minLines: 1,
                maxLines: 4,
                // A desktop caption can span lines like a message; the soft
                // keyboard's action button keeps sending on phones.
                keyboardType: isDesktop
                    ? TextInputType.multiline
                    : TextInputType.text,
                textInputAction: isDesktop
                    ? TextInputAction.newline
                    : TextInputAction.send,
                onSubmitted: (_) => _send(),
                decoration: InputDecoration(
                  hintText: l10n.attachmentCaptionHint,
                  border: const OutlineInputBorder(),
                ),
              ),
              if (widget.replyingToName case final replyingToName?) ...[
                const SizedBox(height: 12),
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
              if (_isBusy) ...[
                const SizedBox(height: 16),
                const LinearProgressIndicator(),
              ],
              if (_hasUnusable) ...[
                const SizedBox(height: 12),
                Text(
                  l10n.attachmentRemoveUnusable,
                  style: TextStyle(color: colorScheme.error),
                ),
              ],
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _editing != null ? null : _cancel,
                    child: Text(l10n.cancel),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _canSend ? _send : null,
                    icon: const Icon(Icons.send_outlined),
                    label: Text(failedSend ? l10n.retry : l10n.messageFileSend),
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

class _AttachmentPreviewTile extends StatelessWidget {
  final PendingAttachment attachment;
  final String? sendError;
  final bool isSpoiler;

  /// False when the image is already shown large above the list.
  final bool showThumbnail;
  final VoidCallback? onRemove;
  final bool isEditable;
  final VoidCallback? onEdit;

  const _AttachmentPreviewTile({
    super.key,
    required this.attachment,
    required this.sendError,
    required this.isSpoiler,
    required this.showThumbnail,
    required this.onRemove,
    required this.isEditable,
    required this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final problem = attachment.problem;
    final error =
        sendError ??
        (problem == null ? null : _attachmentProblemText(l10n, problem));
    final name = attachment.name.isEmpty
        ? l10n.attachmentUnnamed
        : attachment.name;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                _FileSummary(
                  fileName: name,
                  mimeType: attachment.mimeType,
                  size: attachment.isSendable ? attachment.size : null,
                  foreground: colorScheme.onSurface,
                  secondary: colorScheme.onSurfaceVariant,
                  iconBackground: problem == null
                      ? colorScheme.primaryContainer
                      : colorScheme.errorContainer,
                  iconForeground: problem == null
                      ? colorScheme.onPrimaryContainer
                      : colorScheme.onErrorContainer,
                  leading:
                      showThumbnail &&
                          attachment.isImage &&
                          attachment.isSendable
                      ? _AttachmentImagePreview(
                          attachment: attachment,
                          isSpoiler: isSpoiler,
                          size: 44,
                        )
                      : null,
                ),
                if (error != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    error,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: colorScheme.error),
                  ),
                ],
              ],
            ),
          ),
          if (isEditable)
            IconButton(
              tooltip: l10n.attachmentEditImage,
              onPressed: onEdit,
              icon: const Icon(Icons.edit_outlined),
            ),
          IconButton(
            tooltip: l10n.attachmentRemove(name),
            onPressed: onRemove,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }
}

/// A thumbnail or larger preview of an image attachment, decoded at the size
/// it is shown at.
class _AttachmentImagePreview extends StatelessWidget {
  final PendingAttachment attachment;
  final bool isSpoiler;
  final double size;

  const _AttachmentImagePreview({
    required this.attachment,
    required this.isSpoiler,
    required this.size,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final cacheSize = (size * MediaQuery.devicePixelRatioOf(context)).round();
    final fit = size > 100 ? BoxFit.contain : BoxFit.cover;
    Widget fallback(BuildContext context, Object error, StackTrace? stack) =>
        ColoredBox(
          color: colorScheme.surfaceContainerHighest,
          child: Icon(
            Icons.broken_image_outlined,
            color: colorScheme.onSurfaceVariant,
          ),
        );
    final image = switch (attachment.data) {
      AttachmentFile(:final path) => Image.file(
        File(path),
        fit: fit,
        cacheWidth: cacheSize,
        errorBuilder: fallback,
      ),
      AttachmentBytes(:final bytes) => Image.memory(
        bytes,
        fit: fit,
        cacheWidth: cacheSize,
        errorBuilder: fallback,
      ),
    };
    return ClipRRect(
      borderRadius: BorderRadius.circular(size > 100 ? 12 : 8),
      child: SizedBox(
        width: size > 100 ? null : size,
        height: size,
        child: isSpoiler
            ? ImageFiltered(
                imageFilter: ui.ImageFilter.blur(
                  sigmaX: size / 10,
                  sigmaY: size / 10,
                  tileMode: TileMode.decal,
                ),
                child: image,
              )
            : image,
      ),
    );
  }
}

String _attachmentProblemText(
  AppLocalizations l10n,
  AttachmentProblem problem,
) => switch (problem) {
  AttachmentProblem.missing => l10n.attachmentProblemMissing,
  AttachmentProblem.staleReference => l10n.attachmentProblemStale,
  AttachmentProblem.notShared => l10n.attachmentProblemNotShared,
  AttachmentProblem.portalFailed => l10n.attachmentProblemPortalFailed,
  AttachmentProblem.permissionDenied => l10n.attachmentProblemPermission,
  AttachmentProblem.folder => l10n.attachmentProblemFolder,
  AttachmentProblem.empty => l10n.messageFileEmpty,
  AttachmentProblem.unreadable => l10n.attachmentProblemUnreadable,
};

/// Adding attachments that failed before the preview could open.
class _AttachmentFailure {
  final String message;
  final VoidCallback retry;

  const _AttachmentFailure(this.message, {required this.retry});
}

String _clipboardImageErrorText(
  AppLocalizations l10n,
  ClipboardImageError error,
) => switch (error) {
  ClipboardImageError.unreadable => l10n.attachmentPasteUnreadable,
  ClipboardImageError.undecodable => l10n.attachmentPasteUndecodable,
  ClipboardImageError.unencodable => l10n.attachmentPasteUnencodable,
};

/// Shows [content] as a dialog on desktop and a bottom sheet on phones.
Future<void> _showAttachmentSheet(BuildContext context, Widget content) {
  final isMobile = switch (defaultTargetPlatform) {
    TargetPlatform.android || TargetPlatform.iOS => true,
    _ => false,
  };
  if (isMobile) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => content,
    );
  }
  return showDialog<void>(
    context: context,
    builder: (context) => Dialog(child: content),
  );
}

@visibleForTesting
Widget attachmentSendSheetForTesting({
  required List<PendingAttachment> attachments,
  required Future<void> Function(
    PendingAttachment attachment, {
    required String? caption,
    required bool isSpoiler,
    required Cancellation cancellation,
  })
  onSend,
  String? replyingToName,
  Future<PendingAttachment?> Function(
    PendingAttachment attachment, {
    required bool Function() isStillWanted,
  })?
  onEditImage,
}) {
  return _AttachmentSendSheet(
    attachments: attachments,
    replyingToName: replyingToName,
    onSend: onSend,
    onEditImage: onEditImage,
  );
}
