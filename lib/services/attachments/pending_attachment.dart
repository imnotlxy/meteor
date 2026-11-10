/// Attachments that wait in the send preview, wherever they came from: the
/// file and image pickers, a drop from a file manager, or the clipboard.
library;

import 'dart:typed_data';

import 'package:mime/mime.dart' show lookupMimeType;

/// Formats sent as `m.image`: what Matrix clients commonly render inline.
/// Any other image format goes out as a plain file.
const Set<String> inlineImageMimeTypes = {
  'image/png',
  'image/jpeg',
  'image/gif',
  'image/webp',
  'image/bmp',
};

/// Hub does not process larger images, `MAX_IMAGE_INPUT_BYTES` in Rust, so
/// nothing here reads them whole either: the engine would, for a preview or to
/// learn their size.
const maxProcessableImageBytes = 256 << 20;

/// Where the attachment's bytes come from when it is sent.
sealed class AttachmentData {
  const AttachmentData();
}

/// A file Rust reads itself when sending. [size] is what the preview saw;
/// a file that changes size before sending is refused instead of sent.
final class AttachmentFile extends AttachmentData {
  final String path;
  final int size;

  /// A copy only kept until it is sent, such as a file shared from another
  /// app, which Rust then copies however large it is.
  final bool isTemporary;

  const AttachmentFile({
    required this.path,
    required this.size,
    this.isTemporary = false,
  });
}

/// Content that only exists in memory, like a pasted screenshot or an
/// edited image.
final class AttachmentBytes extends AttachmentData {
  final Uint8List bytes;

  const AttachmentBytes(this.bytes);
}

/// Why an attachment cannot be sent. Shown on the attachment in the preview,
/// which refuses to send until it is removed.
enum AttachmentProblem {
  /// The path does not exist.
  missing,

  /// A document portal path that no longer resolves: the grant was revoked
  /// or the portal forgot the document.
  staleReference,

  /// A host path the Flatpak sandbox cannot see, because it came without a
  /// portal grant.
  notShared,

  /// The portal refused to hand the files over.
  portalFailed,
  permissionDenied,
  folder,
  empty,
  unreadable,
}

class PendingAttachment {
  final String name;
  final String mimeType;
  final AttachmentData data;
  final AttachmentProblem? problem;

  /// Pixel size when known up front, e.g. for edited images.
  final int? width;
  final int? height;

  const PendingAttachment({
    required this.name,
    required this.mimeType,
    required this.data,
    this.problem,
    this.width,
    this.height,
  });

  /// An attachment that cannot be sent, kept so the preview can say why.
  factory PendingAttachment.unusable(String name, AttachmentProblem problem) =>
      PendingAttachment(
        name: name,
        mimeType: 'application/octet-stream',
        data: AttachmentBytes(Uint8List(0)),
        problem: problem,
      );

  bool get isSendable => problem == null;

  bool get isImage => inlineImageMimeTypes.contains(mimeType);

  bool get isTooLargeToProcess =>
      mimeType.startsWith('image/') && size > maxProcessableImageBytes;

  /// An image whose metadata cannot be removed, so it can only go out as it
  /// is: HEIC from a phone with its GPS position, or anything too large.
  bool get keepsImageMetadata =>
      mimeType.startsWith('image/') && (!isImage || isTooLargeToProcess);

  /// Sent as `m.video`, with the size, length and still frame the platform
  /// can read from the file.
  bool get isVideo =>
      isSendable && data is AttachmentFile && mimeType.startsWith('video/');

  int get size => switch (data) {
    AttachmentFile(:final size) => size,
    AttachmentBytes(:final bytes) => bytes.length,
  };
}

/// The MIME type a file of [fileName] is sent with, unless its source named
/// a more specific one.
String attachmentMimeType(String fileName, {String? provided}) {
  final trimmed = provided?.trim();
  if (trimmed != null && trimmed.isNotEmpty) {
    return trimmed;
  }
  return lookupMimeType(fileName.toLowerCase()) ?? 'application/octet-stream';
}

/// The last segment of [path], for display and as the sent file name.
String attachmentFileName(String path) {
  final segments = path.split(RegExp(r'[/\\]'));
  final name = segments.isEmpty ? '' : segments.last.trim();
  return name.isEmpty ? 'attachment' : name;
}
