/// Drops from other apps and clipboard attachments, delivered by the Linux
/// runner (`linux/runner/attachment_transfer.cc`). Other platforms have no
/// implementation yet: nothing is dropped and pastes stay plain text.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:meteor/services/attachments/file_transfer.dart';

/// What a paste would insert: an attachment, or plain text as usual.
sealed class ClipboardAttachment {
  const ClipboardAttachment();
}

final class ClipboardImage extends ClipboardAttachment {
  final Uint8List bytes;
  final String mimeType;

  const ClipboardImage(this.bytes, this.mimeType);
}

final class ClipboardFiles extends ClipboardAttachment {
  final TransferredFiles files;

  const ClipboardFiles(this.files);
}

/// Why an image on the clipboard could not be taken; none of the formats it
/// was offered in gave a usable image.
enum ClipboardImageError {
  /// The source app sent no data.
  unreadable,

  /// The data is not a valid image.
  undecodable,

  /// The image could not be converted to PNG.
  unencodable,
}

/// The clipboard holds an image that could not be read. The paste must not
/// fall back to text, which would quietly insert whatever came with it.
final class ClipboardImageFailure extends ClipboardAttachment {
  final ClipboardImageError error;

  const ClipboardImageFailure(this.error);
}

/// Nothing to attach; the paste inserts text.
final class ClipboardText extends ClipboardAttachment {
  const ClipboardText();
}

/// Classifies what the runner found on the clipboard. Copied files only count
/// when they name local files or a portal key; a copied web link is text.
ClipboardAttachment classifyClipboard(Object? payload) {
  if (payload is! Map) {
    return const ClipboardText();
  }
  switch (payload['kind']) {
    case 'image':
      final bytes = payload['bytes'];
      final mimeType = payload['mimeType'];
      if (bytes is Uint8List && bytes.isNotEmpty && mimeType is String) {
        return ClipboardImage(bytes, mimeType);
      }
      return const ClipboardImageFailure(ClipboardImageError.unreadable);
    case 'imageError':
      return ClipboardImageFailure(
        ClipboardImageError.values.asNameMap()[payload['error']] ??
            ClipboardImageError.unreadable,
      );
    case 'files':
      final files = TransferredFiles.fromChannel(payload);
      if (!resolveTransferPaths(files).isEmpty) {
        return ClipboardFiles(files);
      }
  }
  return const ClipboardText();
}

sealed class AttachmentDragEvent {
  /// In logical pixels from the window's top left corner.
  final Offset position;

  const AttachmentDragEvent(this.position);
}

final class AttachmentDragOver extends AttachmentDragEvent {
  const AttachmentDragOver(super.position);
}

/// The drag left the window, or was dropped (which always follows a leave).
final class AttachmentDragLeave extends AttachmentDragEvent {
  const AttachmentDragLeave() : super(Offset.zero);
}

final class AttachmentDrop extends AttachmentDragEvent {
  final TransferredFiles files;

  const AttachmentDrop(super.position, this.files);
}

class AttachmentTransfer {
  AttachmentTransfer._();

  static final AttachmentTransfer instance = AttachmentTransfer._();

  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/attachment_transfer',
  );

  bool get isSupported => !kIsWeb && Platform.isLinux;

  late final StreamController<AttachmentDragEvent> _drags =
      StreamController<AttachmentDragEvent>.broadcast(
        onListen: () => _channel.setMethodCallHandler(_handle),
      );

  Stream<AttachmentDragEvent> get drags => _drags.stream;

  Future<void> _handle(MethodCall call) async {
    final arguments = call.arguments;
    final map = arguments is Map ? arguments : const <Object?, Object?>{};
    final position = Offset(
      (map['x'] as num?)?.toDouble() ?? 0,
      (map['y'] as num?)?.toDouble() ?? 0,
    );
    switch (call.method) {
      case 'dragOver':
        _drags.add(AttachmentDragOver(position));
      case 'dragLeave':
        _drags.add(const AttachmentDragLeave());
      case 'drop':
        _drags.add(AttachmentDrop(position, TransferredFiles.fromChannel(map)));
    }
  }

  /// What a paste in the composer should do. Fails over to text whenever
  /// the clipboard cannot be read as an attachment.
  Future<ClipboardAttachment> readClipboard() async {
    if (!isSupported) {
      return const ClipboardText();
    }
    try {
      return classifyClipboard(await _channel.invokeMethod<Object>('read'));
    } on PlatformException {
      return const ClipboardText();
    } on MissingPluginException {
      return const ClipboardText();
    }
  }
}
