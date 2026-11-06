import 'package:meteor/models/json.dart';

/// Where an MSC2545 image pack lives, which decides who can edit it.
enum ImagePackSource {
  /// The account's personal pack, editable by the user.
  user,

  /// A pack defined in the state of the room being viewed.
  room,

  /// A pack from another room that the user enabled in every room.
  global,
}

/// A custom sticker or emoticon from an MSC2545 image pack.
class ImagePackImage {
  final String shortcode;
  final String url;
  final String? body;
  final int? width;
  final int? height;
  final String? mimeType;
  final int? size;
  final bool isSticker;
  final bool isEmoticon;

  const ImagePackImage({
    required this.shortcode,
    required this.url,
    this.body,
    this.width,
    this.height,
    this.mimeType,
    this.size,
    this.isSticker = true,
    this.isEmoticon = true,
  });

  /// Text shown for the image where it cannot be rendered.
  String get label {
    final trimmedBody = body?.trim();
    return trimmedBody == null || trimmedBody.isEmpty ? shortcode : trimmedBody;
  }

  /// Decodes `ImagePackImageData` from `native/meteor-dto/src/image_packs.rs`.
  factory ImagePackImage.fromJson(JsonMap json) {
    return ImagePackImage(
      shortcode: json.string('shortcode'),
      url: json.string('url'),
      body: json.stringOrNull('body'),
      width: json.integerOrNull('width'),
      height: json.integerOrNull('height'),
      mimeType: json.stringOrNull('mimeType'),
      size: json.integerOrNull('size'),
      isSticker: json.boolean('isSticker'),
      isEmoticon: json.boolean('isEmoticon'),
    );
  }

  JsonMap toJson() => {
    'shortcode': shortcode,
    'url': url,
    'body': body,
    'width': width,
    'height': height,
    'mimeType': mimeType,
    'size': size,
    'isSticker': isSticker,
    'isEmoticon': isEmoticon,
  };
}

/// A named set of custom stickers and emoticons (MSC2545).
class ImagePack {
  final String id;
  final ImagePackSource source;
  final String displayName;
  final String? avatarUrl;
  final String? roomId;
  final String? stateKey;
  final bool isEnabledGlobally;
  final List<ImagePackImage> images;

  const ImagePack({
    required this.id,
    required this.source,
    required this.displayName,
    this.avatarUrl,
    this.roomId,
    this.stateKey,
    this.isEnabledGlobally = false,
    this.images = const [],
  });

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

  /// Decodes `ImagePackData` from `native/meteor-dto/src/image_packs.rs`.
  factory ImagePack.fromJson(JsonMap json) {
    return ImagePack(
      id: json.string('id'),
      source: enumFromJson(ImagePackSource.values, json.string('source')),
      displayName: json.string('displayName'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      roomId: json.stringOrNull('roomId'),
      stateKey: json.stringOrNull('stateKey'),
      isEnabledGlobally: json.boolean('isEnabledGlobally'),
      images: json.list('images', ImagePackImage.fromJson),
    );
  }
}
