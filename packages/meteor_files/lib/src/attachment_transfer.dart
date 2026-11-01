import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Why the FileTransfer portal handed over no files.
enum PortalFailure {
  /// No document portal on the session bus.
  unavailable,

  /// The portal refused the key: it expired, was already used, or the
  /// source cancelled the transfer.
  failed,
}

/// The file representations a drop or the clipboard offered.
///
/// Files arrive as an XDG FileTransfer portal key, resolved here into
/// document portal paths (`/run/user/<uid>/doc/…`), and usually also as a
/// `text/uri-list` of the source's own paths. Inside a Flatpak sandbox only
/// the portal paths are guaranteed to be readable.
@immutable
class TransferredFiles {
  /// Document portal paths, when a portal key was offered and resolved.
  final List<String> portalPaths;

  /// Set when a portal key was offered but could not be resolved.
  final PortalFailure? portalFailure;

  /// The `text/uri-list` the source offered alongside, if any.
  final String? uriList;

  const TransferredFiles({
    this.portalPaths = const [],
    this.portalFailure,
    this.uriList,
  });

  factory TransferredFiles._fromChannel(Map<Object?, Object?> map) {
    final portalPaths = map['portalPaths'];
    final uriList = map['uriList'];
    return TransferredFiles(
      portalPaths: portalPaths is List
          ? portalPaths.whereType<String>().where((p) => p.isNotEmpty).toList()
          : const [],
      portalFailure: switch (map['portalError']) {
        'unavailable' => PortalFailure.unavailable,
        'failed' => PortalFailure.failed,
        _ => null,
      },
      uriList: uriList is String ? uriList : null,
    );
  }
}

/// What the clipboard holds: an attachment, or plain text as usual.
sealed class ClipboardAttachment {
  const ClipboardAttachment();
}

final class ClipboardImage extends ClipboardAttachment {
  final Uint8List bytes;
  final String mimeType;

  const ClipboardImage(this.bytes, this.mimeType);
}

/// Copied files. A copied web link arrives as a `text/uri-list` too, so the
/// files may name nothing local.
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

/// The clipboard holds an image that could not be read. A paste must not
/// fall back to text, which would quietly insert whatever came with it.
final class ClipboardImageFailure extends ClipboardAttachment {
  final ClipboardImageError error;

  const ClipboardImageFailure(this.error);
}

/// Nothing to attach; a paste inserts text.
final class ClipboardText extends ClipboardAttachment {
  const ClipboardText();
}

ClipboardAttachment _clipboardAttachment(Object? payload) {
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
      return ClipboardFiles(TransferredFiles._fromChannel(payload));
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

/// Files dragged from other apps onto the window, and attachments on the
/// clipboard. Only Linux has an implementation: elsewhere nothing is
/// dropped and pastes stay plain text.
class AttachmentTransfer {
  AttachmentTransfer._();

  static final AttachmentTransfer _platform = AttachmentTransfer._();
  static AttachmentTransfer _instance = _platform;

  static AttachmentTransfer get instance => _instance;

  /// Replaces [instance] with a fake; null restores the platform's.
  @visibleForTesting
  static set instanceForTesting(AttachmentTransfer? transfer) =>
      _instance = transfer ?? _platform;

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
        _drags.add(
          AttachmentDrop(position, TransferredFiles._fromChannel(map)),
        );
    }
  }

  /// What the clipboard holds. Fails over to text whenever it cannot be
  /// read as an attachment.
  Future<ClipboardAttachment> readClipboard() async {
    if (!isSupported) {
      return const ClipboardText();
    }
    try {
      return _clipboardAttachment(await _channel.invokeMethod<Object>('read'));
    } on PlatformException {
      return const ClipboardText();
    } on MissingPluginException {
      return const ClipboardText();
    }
  }
}
