/// The sheet that shows attachments, with captions, before they are sent.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/services/cancellation.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/video_metadata.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:meteor_files/meteor_files.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';
import 'package:meteor/widgets/focus_return.dart';

/// Sends one attachment; [video] is what the preview read of a video, so it
/// is not read twice. The preview deletes its still frame afterwards.
typedef AttachmentSender = Future<void> Function(
  PendingAttachment attachment, {
  required String? caption,
  required bool isSpoiler,
  required bool sendOriginal,
  required VideoMetadata? video,
});

/// Deletes a video's still frame the way [_deleteStillFrame] does; tests
/// substitute their own, as nothing else tells them when it is gone.
typedef StillFrameDelete = Future<void> Function(String path);

Future<void> _deleteStillFrame(String path) => File(path).delete();

/// Opens the editor only while [isStillWanted] holds once the image is
/// read, so a preview that went away meanwhile gets no editor of its own.
typedef AttachmentImageEditor = Future<PendingAttachment?> Function(
  PendingAttachment attachment, {
  required bool Function() isStillWanted,
});

/// The preview every attachment passes before it is sent, whether it was
/// picked, dropped or pasted. Attachments can be removed, images edited,
/// marked as spoilers or kept from being compressed, images and videos sent
/// with their metadata, and a caption goes with the last attachment. The
/// composer is never touched, so cancelling keeps whatever was typed there.
///
/// Videos are read once, as soon as the sheet opens, for the still frame and
/// length shown here and sent along. Each still frame is a temporary file
/// the sheet deletes once its video is sent, removed or the sheet closes;
/// a video already being sent keeps its still frame until that send ends.
///
/// A failed send keeps the sheet open with the error on the attachment;
/// attachments sent before it leave the list. Cancelling while sending
/// closes the sheet and sends nothing more, including a video whose still
/// frame is still being taken, which a broken file can make take forever.
/// While an image is being edited nothing else in the sheet can change, so
/// the edit always lands on the attachment it started from.
class AttachmentSendSheet extends StatefulWidget {
  final List<PendingAttachment> attachments;
  final String? replyingToName;
  final AttachmentSender onSend;
  final AttachmentImageEditor? onEditImage;
  final VideoMetadataRead readVideoMetadata;
  final StillFrameDelete deleteStillFrame;

  const AttachmentSendSheet({
    super.key,
    required this.attachments,
    required this.replyingToName,
    required this.onSend,
    required this.readVideoMetadata,
    this.onEditImage,
    this.deleteStillFrame = _deleteStillFrame,
  });

  @override
  State<AttachmentSendSheet> createState() => _AttachmentSendSheetState();
}

class _PreviewedAttachment {
  final int id;
  PendingAttachment attachment;
  String? sendError;

  /// The hub found while sending that it cannot remove this image's or
  /// video's metadata.
  bool wasRefusedForMetadata = false;

  /// What is read of a video; null for anything else.
  Future<VideoMetadata?>? video;

  /// While a send is under way the send owns the still frame, which it may
  /// still read after the sheet is gone.
  bool isSending = false;

  _PreviewedAttachment(this.id, this.attachment);

  /// Only the user can decide that such an image goes out as it is.
  bool get needsOriginal =>
      attachment.keepsImageMetadata || wasRefusedForMetadata;
}

class _AttachmentSendSheetState extends State<AttachmentSendSheet> {
  final TextEditingController _captionController = TextEditingController();
  late final FocusNode _captionFocusNode = FocusNode(
    onKeyEvent: _handleCaptionKey,
  );
  late final List<_PreviewedAttachment> _items = [
    for (final (index, attachment) in widget.attachments.indexed)
      _PreviewedAttachment(index, attachment)..video = _readVideo(attachment),
  ];
  bool _isSpoiler = false;
  bool _sendsOriginal = false;
  bool _isSending = false;
  final Cancellation _cancellation = Cancellation();
  _PreviewedAttachment? _editing;

  bool get _isBusy => _isSending || _editing != null;
  bool get _hasUnusable => _items.any((item) => !item.attachment.isSendable);
  bool get _hasImages => _items.any((item) => item.attachment.isImage);

  /// What the switch to send originals is about, by what it changes.
  bool get _hasOriginalImages => _items.any(
    (item) => item.attachment.isImage || item.attachment.keepsImageMetadata,
  );
  bool get _hasOriginalVideos => _items.any((item) => item.attachment.isVideo);
  bool get _needsOriginal => _items.any((item) => item.needsOriginal);
  bool get _canSend =>
      _items.isNotEmpty &&
      !_hasUnusable &&
      !_isBusy &&
      (_sendsOriginal || !_needsOriginal);

  @override
  void dispose() {
    _cancellation.cancel();
    _items.where((item) => !item.isSending).forEach(_discardVideo);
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

  /// Reading stops once the sheet is cancelled, which is what ends the wait
  /// on a file the platform never finishes reading.
  Future<VideoMetadata?>? _readVideo(PendingAttachment attachment) {
    if (!attachment.isVideo) {
      return null;
    }
    final path = (attachment.data as AttachmentFile).path;
    return widget
        .readVideoMetadata(path, cancelled: _cancellation.whenCancelled)
        .then<VideoMetadata?>((video) => video, onError: (_) => null);
  }

  /// Deletes the still frame once the read finishes, also when that is only
  /// after the attachment left the sheet.
  void _discardVideo(_PreviewedAttachment item) {
    final video = item.video;
    final deleteStillFrame = widget.deleteStillFrame;
    item.video = null;
    unawaited(
      video
          ?.then((video) async {
            if (video?.thumbnail case final thumbnail?) {
              await deleteStillFrame(thumbnail.path);
            }
          })
          .then<void>((_) {}, onError: (_) {}),
    );
  }

  void _remove(_PreviewedAttachment item) {
    _discardVideo(item);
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
        item.wasRefusedForMetadata = false;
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
      final video = await item.video;
      if (!mounted || _cancellation.isCancelled) {
        return;
      }
      String? error;
      var refusedForMetadata = false;
      item.isSending = true;
      try {
        await widget.onSend(
          attachment,
          caption: _items.length == 1 && caption.isNotEmpty ? caption : null,
          isSpoiler: _isSpoiler && attachment.isImage,
          sendOriginal:
              _sendsOriginal && (attachment.isImage || attachment.isVideo),
          video: video,
        );
      } on HubException catch (exception) {
        if (exception.isSessionEnd) return;
        refusedForMetadata =
            exception.code == HubErrorCode.metadataNotRemovable;
        error = hubErrorMessage(l10n, failure, exception);
      } catch (_) {
        error = failure;
      } finally {
        item.isSending = false;
        // A failed send keeps its still frame for the retry, unless no
        // retry can come any more.
        if (error == null || !mounted || _cancellation.isCancelled) {
          _discardVideo(item);
        }
      }
      if (!mounted || _cancellation.isCancelled) {
        return;
      }
      if (error != null) {
        setState(() {
          item.wasRefusedForMetadata = refusedForMetadata;
          item.sendError = refusedForMetadata ? null : error;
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
    final single = _items.length == 1 ? _items.single : null;
    final showsLargePreview =
        single != null &&
        (single.video != null ||
            (single.attachment.isImage &&
                single.attachment.isSendable &&
                !single.attachment.isTooLargeToProcess));
    final failedSend = _items.any((item) => item.sendError != null);
    final isDesktop = isDesktopPlatform(Theme.of(context).platform);
    final originalSwitch = _OriginalSwitchText.of(
      l10n,
      images: _hasOriginalImages,
      videos: _hasOriginalVideos,
    );

    return PopScope(
      canPop: !_isBusy,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            24,
            22,
            24,
            // A bottom sheet reaches under the navigation bar, which the
            // keyboard covers while it is up.
            18 +
                math.max(
                  MediaQuery.viewInsetsOf(context).bottom,
                  MediaQuery.paddingOf(context).bottom,
                ),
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
                        if (single.video case final video?)
                          _AttachmentVideoPreview(video: video, size: 240)
                        else
                          _AttachmentImagePreview(
                            attachment: single.attachment,
                            isSpoiler: _isSpoiler,
                            size: 240,
                          ),
                        const SizedBox(height: 12),
                      ],
                      for (final item in _items)
                        _AttachmentPreviewTile(
                          key: ValueKey(item.id),
                          attachment: item.attachment,
                          video: item.video,
                          sendError: item.sendError,
                          metadataNotice: item.needsOriginal && !_sendsOriginal
                              ? originalSwitch.noticeFor(item.attachment)
                              : null,
                          isSpoiler: _isSpoiler,
                          showThumbnail: !showsLargePreview,
                          onRemove: _isBusy ? null : () => _remove(item),
                          isEditable:
                              widget.onEditImage != null &&
                              item.attachment.isImage &&
                              item.attachment.isSendable &&
                              !item.attachment.isTooLargeToProcess,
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
                      if (_hasImages || _hasOriginalVideos || _needsOriginal)
                        SwitchListTile(
                          value: _sendsOriginal,
                          onChanged: _isSending
                              ? null
                              : (value) =>
                                    setState(() => _sendsOriginal = value),
                          secondary: const Icon(Icons.high_quality_outlined),
                          title: Text(originalSwitch.title),
                          subtitle: Text(originalSwitch.description),
                          contentPadding: EdgeInsets.zero,
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              FocusReturn(
                busy: _isSending,
                child: TextField(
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

/// What the switch to send originals says, which depends on whether it
/// sends images, videos or both as they are.
class _OriginalSwitchText {
  final AppLocalizations l10n;
  final String title;
  final String description;

  const _OriginalSwitchText._(this.l10n, this.title, this.description);

  factory _OriginalSwitchText.of(
    AppLocalizations l10n, {
    required bool images,
    required bool videos,
  }) => switch ((images, videos)) {
    (true, true) => _OriginalSwitchText._(
      l10n,
      l10n.attachmentSendOriginalMedia,
      l10n.attachmentSendOriginalMediaDescription,
    ),
    (false, true) => _OriginalSwitchText._(
      l10n,
      l10n.attachmentSendOriginalVideo,
      l10n.attachmentSendOriginalVideoDescription,
    ),
    _ => _OriginalSwitchText._(
      l10n,
      l10n.attachmentSendOriginal,
      l10n.attachmentSendOriginalDescription,
    ),
  };

  String noticeFor(PendingAttachment attachment) => attachment.isVideo
      ? l10n.attachmentVideoMetadataNotRemovable(title)
      : l10n.attachmentMetadataNotRemovable(title);
}

class _AttachmentPreviewTile extends StatelessWidget {
  final PendingAttachment attachment;
  final Future<VideoMetadata?>? video;
  final String? sendError;

  /// Why the attachment waits for its original to be asked for.
  final String? metadataNotice;
  final bool isSpoiler;

  /// False when the image is already shown large above the list.
  final bool showThumbnail;
  final VoidCallback? onRemove;
  final bool isEditable;
  final VoidCallback? onEdit;

  const _AttachmentPreviewTile({
    super.key,
    required this.attachment,
    required this.video,
    required this.sendError,
    required this.metadataNotice,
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
        (problem == null ? null : _attachmentProblemText(l10n, problem)) ??
        metadataNotice;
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
                FutureBuilder<VideoMetadata?>(
                  future: video,
                  builder: (context, snapshot) => FileSummary(
                    detail: switch (snapshot.data?.duration) {
                      final duration? => formatMediaDuration(duration),
                      null => null,
                    },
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
                    leading: switch (video) {
                      final video? when showThumbnail =>
                        _AttachmentVideoPreview(video: video, size: 44),
                      _
                          when showThumbnail &&
                              attachment.isImage &&
                              attachment.isSendable &&
                              !attachment.isTooLargeToProcess =>
                        _AttachmentImagePreview(
                          attachment: attachment,
                          isSpoiler: isSpoiler,
                          size: 44,
                        ),
                      _ => null,
                    },
                  ),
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

/// A video attachment's still frame once it is read, a placeholder until
/// then and for a video the platform cannot read. The large preview also
/// shows the video's length, which the list shows beside its name.
class _AttachmentVideoPreview extends StatelessWidget {
  final Future<VideoMetadata?> video;
  final double size;

  const _AttachmentVideoPreview({required this.video, required this.size});

  @override
  Widget build(BuildContext context) {
    final isLarge = size > 100;
    final cacheWidth = (size * MediaQuery.devicePixelRatioOf(context)).round();
    return FutureBuilder<VideoMetadata?>(
      future: video,
      builder: (context, snapshot) {
        final metadata = snapshot.data;
        final thumbnail = metadata?.thumbnail;
        const placeholder = VideoPlaceholder(blurhash: null);
        final frame = Stack(
          fit: StackFit.expand,
          children: [
            if (thumbnail == null)
              placeholder
            else
              Image.file(
                File(thumbnail.path),
                fit: BoxFit.cover,
                cacheWidth: cacheWidth,
                errorBuilder: (context, error, stack) => placeholder,
              ),
            if (isLarge)
              PositionedDirectional(
                end: 8,
                bottom: 8,
                child: VideoBadge(duration: metadata?.duration),
              )
            else
              const Center(child: VideoBadge(duration: null)),
          ],
        );
        if (!isLarge) {
          return ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox.square(dimension: size, child: frame),
          );
        }
        final aspectRatio = switch (metadata) {
          VideoMetadata(:final width, :final height)
              when width > 0 && height > 0 =>
            width / height,
          _ => 16 / 9,
        };
        return SizedBox(
          height: size,
          child: Center(
            child: AspectRatio(
              aspectRatio: aspectRatio,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: frame,
              ),
            ),
          ),
        );
      },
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
class AttachmentFailure {
  /// What kept a pasted image from being taken off the clipboard.
  final ClipboardImageError? clipboardError;

  /// Whether a photo or video was asked for with no camera app to take it.
  final bool isNoCameraApp;
  final VoidCallback retry;

  const AttachmentFailure.pasting(
    ClipboardImageError this.clipboardError, {
    required this.retry,
  }) : isNoCameraApp = false;

  const AttachmentFailure.adding({
    required this.isNoCameraApp,
    required this.retry,
  }) : clipboardError = null;

  String message(AppLocalizations l10n) => switch (clipboardError) {
    final error? => clipboardImageErrorText(l10n, error),
    null when isNoCameraApp => l10n.composeNoCameraApp,
    null => l10n.attachmentAddFailed,
  };
}

String clipboardImageErrorText(
  AppLocalizations l10n,
  ClipboardImageError error,
) => switch (error) {
  ClipboardImageError.unreadable => l10n.attachmentPasteUnreadable,
  ClipboardImageError.undecodable => l10n.attachmentPasteUndecodable,
  ClipboardImageError.unencodable => l10n.attachmentPasteUnencodable,
};

/// Shows [content] as a bottom sheet in a narrow window and a dialog in a wide
/// one.
Future<void> showAttachmentSheet(BuildContext context, Widget content) {
  if (MediaQuery.sizeOf(context).width < kTwoPaneBreakpoint) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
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
    required bool sendOriginal,
    required VideoMetadata? video,
  })
  onSend,
  String? replyingToName,
  Future<PendingAttachment?> Function(
    PendingAttachment attachment, {
    required bool Function() isStillWanted,
  })?
  onEditImage,
  VideoMetadataRead? readVideoMetadata,
  Future<void> Function(String path) deleteStillFrame = _deleteStillFrame,
}) {
  return AttachmentSendSheet(
    attachments: attachments,
    replyingToName: replyingToName,
    onSend: onSend,
    onEditImage: onEditImage,
    readVideoMetadata: readVideoMetadata ?? (path, {cancelled}) async => null,
    deleteStillFrame: deleteStillFrame,
  );
}
