import 'package:characters/characters.dart';
import 'package:meteor/models/json.dart';

/// What a card under a message shows of the web page it links to. Mirrors
/// `LinkPreviewData` in `native/meteor-dto/src/link_previews.rs`.
class LinkPreview {
  /// The address in the message, which the card opens.
  final String url;
  final String? title;
  final String? description;
  final String? siteName;

  /// The page's picture as the JSON of a media source, like
  /// `ChatImage.source`.
  final String? imageSource;
  final int? imageWidth;
  final int? imageHeight;

  const LinkPreview({
    required this.url,
    this.title,
    this.description,
    this.siteName,
    this.imageSource,
    this.imageWidth,
    this.imageHeight,
  });

  factory LinkPreview.fromJson(JsonMap json) => LinkPreview(
    url: json.string('url'),
    title: json.stringOrNull('title'),
    description: json.stringOrNull('description'),
    siteName: json.stringOrNull('siteName'),
    imageSource: json.stringOrNull('imageSource'),
    imageWidth: json.integerOrNull('imageWidth'),
    imageHeight: json.integerOrNull('imageHeight'),
  );

  /// The host the page is on.
  String get host => Uri.tryParse(url)?.host ?? url;

  /// The host as the card names it, without the `www.` most sites answer
  /// under.
  String get domain {
    final host = this.host;
    return host.startsWith('www.') && host.length > 4
        ? host.substring(4)
        : host;
  }

  /// The letter that stands for the site where it has no picture.
  String get initial {
    final name = siteName?.trim();
    return (name == null || name.isEmpty ? domain : name).characters
        .take(1)
        .toUpperCase()
        .toString();
  }
}

/// What the homeserver answered about a page, and until when the answer
/// holds. Mirrors `LinkPreviewAnswerData` in
/// `native/meteor-dto/src/link_previews.rs`.
class LinkPreviewAnswer {
  final LinkPreview? preview;

  /// When the page is to be asked about again; null where the answer is not
  /// to be kept at all.
  final DateTime? freshUntil;

  const LinkPreviewAnswer({this.preview, this.freshUntil});

  factory LinkPreviewAnswer.fromJson(JsonMap json) {
    final preview = json.mapOrNull('preview');
    final freshUntil = json.integerOrNull('freshUntil');
    return LinkPreviewAnswer(
      preview: preview == null ? null : LinkPreview.fromJson(preview),
      freshUntil: freshUntil == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(freshUntil),
    );
  }
}
