import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart' as file_selector;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/pages/chat_room/composer/attachment_send_sheet.dart';
import 'package:meteor/pages/chat_room/composer/chat_composer.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/attachments/file_transfer.dart';
import 'package:meteor/services/attachments/image_size.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/video_metadata.dart';
import 'package:meteor_files/meteor_files.dart';

/// What [ComposerAttachments] ask of the page.
abstract interface class ComposerAttachmentsEffects {
  /// What the system's picker calls the photos and videos it offers.
  String get mediaFilterLabel;

  /// Shows [attachments] for the user to look through, edit and send with
  /// [onSend]; returns once the preview has closed.
  Future<void> previewAttachments(
    List<PendingAttachment> attachments, {
    required String? replyingToName,
    required AttachmentSender onSend,
    required AttachmentImageEditor onEditImage,
  });

  /// Opens the image editor over the preview; null when the user left it
  /// without a result.
  Future<ImageEditorResult?> editImage(Uint8List bytes);
}

/// Adds attachments to a chat room: picked, dropped or pasted ones are
/// previewed in a sheet and sent from there, each as a message of its own.
class ComposerAttachments extends ChangeNotifier {
  ComposerAttachments(
    this._parts, {
    required this._mediaPicker,
    required this._shares,
  });

  final ChatRoomParts _parts;
  final MediaPicker _mediaPicker;
  final IncomingShares _shares;
  bool _isDisposed = false;

  ComposerAttachmentsEffects get _effects => _parts.effects;

  String get roomId => _parts.roomId;
  String? get threadRootEventId => _parts.threadRootEventId;
  ChatComposer get _composer => _parts.composer;
  ChatMessage? get _replyingToMessage => _composer.replyingToMessage;
  ChatMessage? get _editingMessage => _composer.editingMessage;
  void _returnToLive() => _parts.timeline.returnToLive();
  void _endReplyAfterSending(String? replyToEventId) =>
      _composer.endReplyAfterSending(replyToEventId);
  bool get _isClosedToSending => _parts.status.isClosedToSending;

  void _update(VoidCallback change) {
    change();
    notifyListeners();
  }

  bool _isPreparingAttachments = false;
  bool get isPreparing => _isPreparingAttachments;
  bool _isPreviewingAttachments = false;

  /// The last attempt to add attachments, if it failed. Shown above the
  /// composer, where it happened, with a way to try it again.
  AttachmentFailure? _attachmentFailure;
  AttachmentFailure? get failure => _attachmentFailure;

  bool get canAdd =>
      !_isClosedToSending &&
      _editingMessage == null &&
      !_isPreparingAttachments &&
      !_isPreviewingAttachments;

  Future<void> pickMedia() {
    final filterLabel = _effects.mediaFilterLabel;
    return _addAttachments(() async {
      final picked = await _mediaPicker.pickMedia(filterLabel: filterLabel);
      return [for (final media in picked) await _inspectMedia(media)];
    });
  }

  Future<void> captureMedia() => _addAttachments(() async {
    final media = await _mediaPicker.captureMedia();
    return [if (media != null) await _inspectMedia(media)];
  });

  Future<void> takePhoto() => _addAttachments(() async {
    final photo = await _mediaPicker.takePhoto();
    return [if (photo != null) await _inspectMedia(photo)];
  });

  Future<void> recordVideo() => _addAttachments(() async {
    final video = await _mediaPicker.recordVideo();
    return [if (video != null) await _inspectMedia(video)];
  });

  Future<PendingAttachment> _inspectMedia(PickedMedia media) =>
      inspectAttachmentPath(media.path, mimeType: media.mimeType);

  Future<void> pickAndSendFile() => _addAttachments(() async {
    final files = await file_selector.openFiles();
    return [
      for (final file in files)
        await inspectAttachmentPath(file.path, mimeType: file.mimeType),
    ];
  });

  void drop(TransferredFiles files) {
    if (!canAdd) {
      return;
    }
    unawaited(_addAttachments(() => inspectTransferredFiles(files)));
  }

  /// Takes a paste in the composer when the clipboard holds an image or
  /// copied files; with only text there, the composer pastes as usual.
  Future<bool> paste() async {
    if (!canAdd) {
      return false;
    }
    final clipboard = await AttachmentTransfer.instance.readClipboard();
    if (_isDisposed) {
      if (clipboard case ClipboardFiles(:final files)) {
        unawaited(files.discardCopies());
      }
      return true;
    }
    switch (clipboard) {
      case ClipboardText():
        return false;
      case ClipboardDeclined():
        return true;
      case ClipboardFiles(:final files) when !offersAttachments(files):
        unawaited(files.discardCopies());
        return false;
      case ClipboardImageFailure(:final error):
        _update(() {
          _attachmentFailure = AttachmentFailure.pasting(
            error,
            retry: () {
              dismissFailure();
              unawaited(paste());
            },
          );
        });
      case ClipboardImage(:final bytes, :final mimeType):
        _addPastedImage(bytes, mimeType);
      case ClipboardFiles(:final files):
        unawaited(_addPastedFiles(files));
    }
    return true;
  }

  /// Takes an image a keyboard inserts, like one from its clipboard or a GIF
  /// it found, as if it had been pasted.
  void insertKeyboardContent(KeyboardInsertedContent content) {
    if (!canAdd) {
      return;
    }
    // The engine only inserts what it could open, so no data means an
    // empty image, of which there is nothing to send.
    final bytes = content.data;
    if (bytes == null || bytes.isEmpty) {
      return;
    }
    _addPastedImage(bytes, content.mimeType);
  }

  void _addPastedImage(Uint8List bytes, String mimeType) {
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
  }

  /// Copies of the pasted files go once the preview is done with them, as
  /// shared files do.
  Future<void> _addPastedFiles(TransferredFiles files) async {
    try {
      await _addAttachments(() => inspectTransferredFiles(files));
    } finally {
      await files.discardCopies();
    }
  }

  void watchSharedFiles() {
    if (_parts.isThread) {
      return;
    }
    _shares.delivered.addListener(takeSharedFilesAfterFrame);
    takeSharedFilesAfterFrame();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _shares.delivered.removeListener(takeSharedFilesAfterFrame);
    super.dispose();
  }

  /// Takes the files shared to this room once the composer is free for
  /// them; until then they stay with [IncomingShares], and this runs again
  /// when the composer is done with what kept it busy. An edit, which
  /// attachments can't join, is set aside for them, as it is for shared
  /// text: it waits as pending, to be continued after.
  // The sheet goes up once whatever opened this room has closed the routes
  // above it, which would otherwise close the sheet too.
  void takeSharedFilesAfterFrame() {
    if (_parts.isThread) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isDisposed) {
        return;
      }
      if (_shares.peekDelivered(
            accountId: _parts.hub.accountId,
            roomId: roomId,
          ) ==
          null) {
        return;
      }
      if (_editingMessage != null) {
        _composer.setEditAside();
        return;
      }
      if (!canAdd) {
        return;
      }
      final content = _shares.takeDelivered(
        accountId: _parts.hub.accountId,
        roomId: roomId,
      );
      if (content != null) {
        unawaited(_previewSharedFiles(content));
      }
    });
  }

  /// Files shared from another app go through the same preview as picked
  /// ones; whatever the user does there, their copies go afterwards.
  Future<void> _previewSharedFiles(SharedContent content) async {
    try {
      await _addAttachments(
        () async => [
          for (final file in content.files)
            await inspectAttachmentPath(
              file.path,
              mimeType: file.mimeType,
              isTemporary: true,
            ),
        ],
      );
    } finally {
      await _shares.finish(content);
    }
  }

  void dismissFailure() {
    _update(() {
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
    if (!canAdd) {
      return;
    }
    try {
      await _collectAndPreviewAttachments(collect);
    } finally {
      if (!_isDisposed) {
        takeSharedFilesAfterFrame();
      }
    }
  }

  Future<void> _collectAndPreviewAttachments(
    Future<List<PendingAttachment>> Function() collect,
  ) async {
    _update(() {
      _isPreparingAttachments = true;
      _attachmentFailure = null;
    });
    List<PendingAttachment> attachments;
    try {
      attachments = await collect();
    } catch (error) {
      if (!_isDisposed) {
        _update(() {
          _attachmentFailure = AttachmentFailure.adding(
            isNoCameraApp: error is NoCameraAppException,
            retry: () => unawaited(_addAttachments(collect)),
          );
        });
      }
      return;
    } finally {
      if (!_isDisposed) {
        _update(() {
          _isPreparingAttachments = false;
        });
      }
    }
    if (_isDisposed || attachments.isEmpty || _editingMessage != null) {
      return;
    }
    await _previewAttachments(attachments);
  }

  Future<void> _previewAttachments(List<PendingAttachment> attachments) async {
    final replyingTo = _replyingToMessage;
    final replyToEventId = replyingTo?.eventId;
    var sentAny = false;
    _update(() {
      _isPreviewingAttachments = true;
    });
    try {
      await _effects.previewAttachments(
        attachments,
        replyingToName: replyingTo?.senderName,
        onSend:
            (
              attachment, {
              required caption,
              required isSpoiler,
              required sendOriginal,
              required video,
            }) async {
              await _sendAttachment(
                attachment,
                caption: caption,
                isSpoiler: isSpoiler,
                sendOriginal: sendOriginal,
                replyToEventId: replyToEventId,
                video: video,
              );
              sentAny = true;
            },
        onEditImage: _editAttachmentImage,
      );
    } finally {
      if (!_isDisposed) {
        _update(() {
          _isPreviewingAttachments = false;
        });
      }
    }
    if (_isDisposed || !sentAny) {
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
    required bool sendOriginal,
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
          AttachmentFile() when attachment.isTooLargeToProcess => null,
          AttachmentFile(:final path) => await ImageSize.ofFile(path),
          AttachmentBytes(:final bytes) => await ImageSize.ofBytes(bytes),
        },
      };
      await _parts.hub.sendImage(
        roomId: roomId,
        threadRootEventId: threadRootEventId,
        fileName: attachment.name,
        mimeType: attachment.mimeType,
        sourcePath: data is AttachmentFile ? data.path : null,
        bytes: data is AttachmentBytes ? data.bytes : null,
        width: size?.width.round() ?? 0,
        height: size?.height.round() ?? 0,
        replyToEventId: replyToEventId,
        isSpoiler: isSpoiler,
        caption: caption,
        sendOriginal: sendOriginal,
      );
      return;
    }
    switch (data) {
      case AttachmentFile(:final path, :final size, :final isTemporary)
          when attachment.isVideo:
        // One the platform could not read still goes out, only without a size
        // or still frame for the timeline to show before it is played.
        await _parts.hub.sendVideo(
          roomId: roomId,
          threadRootEventId: threadRootEventId,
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
          isTemporary: isTemporary,
          sendOriginal: sendOriginal,
        );
      case AttachmentFile(:final path, :final size, :final isTemporary):
        await _parts.hub.sendFile(
          roomId: roomId,
          threadRootEventId: threadRootEventId,
          fileName: attachment.name,
          mimeType: attachment.mimeType,
          sourcePath: path,
          fileSize: size,
          caption: caption,
          replyToEventId: replyToEventId,
          isTemporary: isTemporary,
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
    if (_isDisposed || !isStillWanted()) {
      return null;
    }
    final result = await _effects.editImage(bytes);
    if (result == null || result.action != ImageEditorAction.apply) {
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

  String _editedImageFileName(String fileName) {
    final dotIndex = fileName.lastIndexOf('.');
    final baseName = dotIndex <= 0 ? fileName : fileName.substring(0, dotIndex);
    return '${baseName}_edited.png';
  }
}
