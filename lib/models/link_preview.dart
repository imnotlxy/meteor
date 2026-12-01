import 'package:characters/characters.dart';
import 'package:meteor/models/generated/link_previews.g.dart';

export 'package:meteor/models/generated/link_previews.g.dart'
    show LinkPreview, LinkPreviewAnswer;

/// What the user interface asks of a [LinkPreview].
extension LinkPreviewReading on LinkPreview {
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
