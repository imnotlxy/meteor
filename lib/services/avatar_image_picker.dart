import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/avatar_crop.dart';
import 'package:meteor/widgets/avatar_crop_dialog.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

const int _maxAvatarBytes = 10 * 1024 * 1024;

/// The crop preview only needs to look sharp on screen; the crop itself is
/// taken from the full image.
const int _maxPreviewDimension = 2048;

/// An image chosen as a profile, room or space avatar, small enough to upload
/// and in a format the homeserver and other clients can show.
class PickedAvatar {
  final Uint8List bytes;
  final String contentType;

  const PickedAvatar({required this.bytes, required this.contentType});
}

/// Lets the user pick an avatar from the gallery and crop it to a square no
/// larger than [maxAvatarDimension]. Returns `null` when the pick or the crop
/// was cancelled or the image was rejected; rejections are explained since the
/// user would otherwise see nothing happen, through [onRejected] when the
/// caller has a place to show them and with a snackbar otherwise.
Future<PickedAvatar?> pickAvatarImage(
  BuildContext context,
  ImagePicker picker, {
  ValueChanged<String>? onRejected,
}) async {
  final l10n = context.l10n;
  void reject(String message) {
    if (onRejected != null) {
      onRejected(message);
    } else if (context.mounted) {
      showErrorSnackBar(context, message, kind: ErrorVisibility.essential);
    }
  }

  try {
    final image = await picker.pickImage(
      source: ImageSource.gallery,
      requestFullMetadata: false,
    );
    if (image == null) {
      return null;
    }

    if (await image.length() > _maxAvatarBytes) {
      reject(l10n.profileImageTooLarge);
      return null;
    }
    final bytes = await image.readAsBytes();
    if (bytes.isEmpty) {
      reject(l10n.profileImageUnreadable);
      return null;
    }
    if (bytes.length > _maxAvatarBytes) {
      reject(l10n.profileImageTooLarge);
      return null;
    }
    if (_contentTypeForImage(image, bytes) == null) {
      reject(l10n.profileImageUnsupported);
      return null;
    }

    final preview = await _decodePreview(bytes);
    if (preview == null) {
      reject(l10n.profileImageUnreadable);
      return null;
    }
    final AvatarCropRegion? region;
    try {
      if (!context.mounted) return null;
      region = await showAvatarCropDialog(
        context,
        image: preview.image,
        isAnimated: preview.isAnimated,
      );
    } finally {
      preview.image.dispose();
    }
    if (region == null) return null;

    final cropped = await _crop(bytes, region);
    if (cropped == null) {
      reject(l10n.profileImageUnreadable);
      return null;
    }
    if (cropped.bytes.length > _maxAvatarBytes) {
      reject(l10n.profileImageTooLarge);
      return null;
    }
    final contentType = _contentTypeForSignature(cropped.bytes);
    if (contentType == null) {
      reject(l10n.profileImageUnsupported);
      return null;
    }
    return PickedAvatar(bytes: cropped.bytes, contentType: contentType);
  } catch (error) {
    if (onRejected != null) {
      onRejected(l10n.profileImagePickerFailed);
    } else if (context.mounted) {
      showErrorSnackBar(
        context,
        l10n.profileImagePickerFailed,
        details: '$error',
        kind: ErrorVisibility.essential,
      );
    }
    return null;
  }
}

class _CropPreview {
  final ui.Image image;
  final bool isAnimated;

  const _CropPreview(this.image, {required this.isAnimated});
}

/// Decoded by the engine, which applies EXIF orientation just as the crop
/// does, so the preview and the crop agree on which way is up.
Future<_CropPreview?> _decodePreview(Uint8List bytes) async {
  try {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    final codec = await ui.instantiateImageCodecWithSize(
      buffer,
      getTargetSize: (width, height) {
        final scale = math.min(
          1.0,
          _maxPreviewDimension / math.max(width, height),
        );
        return ui.TargetImageSize(
          width: math.max(1, (width * scale).round()),
          height: math.max(1, (height * scale).round()),
        );
      },
    );
    try {
      final frame = await codec.getNextFrame();
      return _CropPreview(frame.image, isAnimated: codec.frameCount > 1);
    } finally {
      codec.dispose();
    }
  } on Exception {
    return null;
  }
}

Future<CroppedAvatar?> _crop(Uint8List bytes, AvatarCropRegion region) async {
  try {
    return await cropAvatar(bytes, region);
  } on Exception {
    return null;
  }
}

String? _contentTypeForImage(XFile image, Uint8List bytes) {
  final mimeType = image.mimeType?.toLowerCase();
  if (mimeType == 'image/jpeg') {
    return 'image/jpeg';
  }
  if (mimeType == 'image/png') {
    return 'image/png';
  }
  if (mimeType == 'image/gif') {
    return 'image/gif';
  }
  if (mimeType == 'image/webp') {
    return 'image/webp';
  }

  final fileName = image.name.toLowerCase();
  if (fileName.endsWith('.jpg') || fileName.endsWith('.jpeg')) {
    return 'image/jpeg';
  }
  if (fileName.endsWith('.png')) {
    return 'image/png';
  }
  if (fileName.endsWith('.gif')) {
    return 'image/gif';
  }
  if (fileName.endsWith('.webp')) {
    return 'image/webp';
  }
  return _contentTypeForSignature(bytes);
}

String? _contentTypeForSignature(Uint8List bytes) {
  if (_hasJpegSignature(bytes)) {
    return 'image/jpeg';
  }
  if (_hasPngSignature(bytes)) {
    return 'image/png';
  }
  if (_hasGifSignature(bytes)) {
    return 'image/gif';
  }
  if (_hasWebpSignature(bytes)) {
    return 'image/webp';
  }
  return null;
}

bool _hasJpegSignature(Uint8List bytes) {
  return bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF;
}

bool _hasPngSignature(Uint8List bytes) {
  return bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0D &&
      bytes[5] == 0x0A &&
      bytes[6] == 0x1A &&
      bytes[7] == 0x0A;
}

bool _hasGifSignature(Uint8List bytes) {
  return bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38 &&
      (bytes[4] == 0x37 || bytes[4] == 0x39) &&
      bytes[5] == 0x61;
}

bool _hasWebpSignature(Uint8List bytes) {
  return bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50;
}
