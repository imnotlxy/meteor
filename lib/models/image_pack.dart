import 'package:meteor/models/generated/image_packs.g.dart';

export 'package:meteor/models/generated/image_packs.g.dart'
    show ImagePack, ImagePackImage, ImagePackSource;

/// What the user interface asks of a [ImagePackImage].
extension ImagePackImageReading on ImagePackImage {
  /// Text shown for the image where it cannot be rendered.
  String get label {
    final trimmedBody = body?.trim();
    return trimmedBody == null || trimmedBody.isEmpty ? shortcode : trimmedBody;
  }
}

/// What the user interface asks of a [ImagePack].
extension ImagePackReading on ImagePack {
  bool get isEditable => source == ImagePackSource.user;

  List<ImagePackImage> get stickers =>
      images.where((image) => image.isSticker).toList(growable: false);

  List<ImagePackImage> get emoticons =>
      images.where((image) => image.isEmoticon).toList(growable: false);

  /// Emoticons whose shortcode contains [query], ignoring case and the colons
  /// around a typed `:shortcode:`.
  List<ImagePackImage> emoticonsMatching(String query) {
    final needle = query.trim().replaceAll(':', '').toLowerCase();
    if (needle.isEmpty) {
      return emoticons;
    }
    return images
        .where(
          (image) =>
              image.isEmoticon &&
              image.shortcode.toLowerCase().contains(needle),
        )
        .toList(growable: false);
  }
}
