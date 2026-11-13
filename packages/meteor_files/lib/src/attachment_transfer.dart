import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'native_clipboard.dart';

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
/// On Linux files arrive as an XDG FileTransfer portal key, resolved here
/// into document portal paths (`/run/user/<uid>/doc/…`), and usually also as
/// a `text/uri-list` of the source's own paths. Inside a Flatpak sandbox only
/// the portal paths are guaranteed to be readable. On macOS and Windows the
/// system names the files directly, in [paths]. On Android the clipboard
/// holds content URIs, and iOS hands pasted files over only for a moment,
/// so they are copied into [temporaryDirectory] and named in [paths] too;
/// whoever takes them calls [discardCopies] when done.
@immutable
class TransferredFiles {
  /// Document portal paths, when a portal key was offered and resolved.
  final List<String> portalPaths;

  /// Local paths the system handed over as they are.
  final List<String> paths;

  /// Set when a portal key was offered but could not be resolved.
  final PortalFailure? portalFailure;

  /// The `text/uri-list` the source offered alongside, if any.
  final String? uriList;

  /// The files offered that could not be taken.
  final List<FileTransferFailure> failures;

  /// Where the copies in [paths] are, when they are copies.
  final String? temporaryDirectory;

  const TransferredFiles({
    this.portalPaths = const [],
    this.paths = const [],
    this.portalFailure,
    this.uriList,
    this.failures = const [],
    this.temporaryDirectory,
  });

  /// Deletes the copies in [temporaryDirectory], if any.
  Future<void> discardCopies() async {
    final directory = temporaryDirectory;
    if (directory == null) return;
    try {
      await Directory(directory).delete(recursive: true);
    } on PathNotFoundException {
      return;
    }
  }

  factory TransferredFiles._fromChannel(Map<Object?, Object?> map) {
    List<String> pathList(Object? value) => value is List
        ? value.whereType<String>().where((p) => p.isNotEmpty).toList()
        : const [];
    final uriList = map['uriList'];
    final failures = map['failures'];
    final temporaryDirectory = map['temporaryDirectory'];
    return TransferredFiles(
      portalPaths: pathList(map['portalPaths']),
      paths: pathList(map['paths']),
      portalFailure: switch (map['portalError']) {
        'unavailable' => PortalFailure.unavailable,
        'failed' => PortalFailure.failed,
        _ => null,
      },
      uriList: uriList is String ? uriList : null,
      failures: [
        if (failures is List)
          for (final failure in failures.whereType<Map<Object?, Object?>>())
            FileTransferFailure(
              failure['name'] as String? ?? '',
              FileTransferError.values.asNameMap()[failure['error']] ??
                  FileTransferError.unreadable,
            ),
      ],
      temporaryDirectory:
          temporaryDirectory is String && temporaryDirectory.isNotEmpty
          ? temporaryDirectory
          : null,
    );
  }
}

/// Why an offered file could not be taken.
enum FileTransferError {
  /// The app that offered it did not let Meteor read it.
  permissionDenied,

  /// It no longer exists.
  missing,
  unreadable,
}

@immutable
class FileTransferFailure {
  /// The file's name as the source gave it; may be empty.
  final String name;
  final FileTransferError error;

  const FileTransferFailure(this.name, this.error);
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

/// The user did not let Meteor read what another app copied, which iOS asks
/// them about. Nothing is pasted, not even text, which would ask again.
final class ClipboardDeclined extends ClipboardAttachment {
  const ClipboardDeclined();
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
    case 'declined':
      return const ClipboardDeclined();
  }
  return const ClipboardText();
}

/// What the Rust clipboard of macOS and Windows answered a paste with,
/// read like the GTK channel's answer.
@visibleForTesting
ClipboardAttachment clipboardAttachmentOf(List<Object?> reply) =>
    _clipboardAttachment(switch (reply) {
      ['files', final List<Object?> paths] => {'kind': 'files', 'paths': paths},
      ['image', final mimeType, final bytes] => {
        'kind': 'image',
        'mimeType': mimeType,
        'bytes': bytes,
      },
      ['imageError', final error] => {'kind': 'imageError', 'error': error},
      _ => null,
    });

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

/// Whether the system named [operatingSystem], as [Platform.operatingSystem]
/// names it, reads attachments off the clipboard here.
@visibleForTesting
bool hasAttachmentClipboard(String operatingSystem) => const {
  'linux',
  'macos',
  'windows',
  'android',
  'ios',
}.contains(operatingSystem);

/// Files dragged from other apps onto the window, which only Linux takes,
/// and attachments on the clipboard, which Linux, macOS, Windows, Android
/// and iOS read. Elsewhere nothing is dropped and pastes stay plain text.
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

  bool get supportsDrops => !kIsWeb && Platform.isLinux;

  bool get supportsClipboard =>
      !kIsWeb && hasAttachmentClipboard(Platform.operatingSystem);

  /// Whether a paste may find an attachment, told without reading the
  /// clipboard, which Android announces to the user and iOS asks them about.
  /// Only Android and iOS answer; elsewhere text fields offer to paste as
  /// they always do.
  Future<bool> clipboardMayHoldAttachment() async {
    if (!supportsClipboard || NativeClipboard.active != null) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>('mayHoldAttachment') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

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
  /// read as an attachment, which on Windows includes while another app
  /// holds the clipboard.
  Future<ClipboardAttachment> readClipboard() async {
    if (!supportsClipboard) {
      return const ClipboardText();
    }
    if (NativeClipboard.active case final native?) {
      return clipboardAttachmentOf(await native.paste());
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
