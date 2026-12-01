import 'package:meteor/models/json.dart';

/// A node of message HTML as Rust parsed it, decoded from
/// `MessageHtmlNodeData` in `native/meteor-dto/src/message_document.rs`:
/// text is a string there, an element an object.
sealed class MessageHtmlNode {
  const MessageHtmlNode();

  factory MessageHtmlNode.fromJson(Object? json) => switch (json) {
    final String text => MessageHtmlText(text),
    final JsonMap element => MessageHtmlElement(
      name: element.string('name'),
      attributes: switch (element.mapOrNull('attributes')) {
        final attributes? => attributes.cast<String, String>(),
        null => const {},
      },
      children: switch (element['children']) {
        final List<Object?> children => List.unmodifiable(
          children.map(MessageHtmlNode.fromJson),
        ),
        _ => const [],
      },
    ),
    _ => throw FormatException('Unknown HTML node', json),
  };
}

final class MessageHtmlText extends MessageHtmlNode {
  final String text;

  const MessageHtmlText(this.text);
}

final class MessageHtmlElement extends MessageHtmlNode {
  /// The tag name, in lower case.
  final String name;
  final Map<String, String> attributes;
  final List<MessageHtmlNode> children;

  const MessageHtmlElement({
    required this.name,
    this.attributes = const {},
    this.children = const [],
  });
}

/// What a message is turned back into the content of its composer from,
/// decoded from `MessageHtmlContentsData` in
/// `native/meteor-dto/src/message_document.rs`.
class MessageHtmlContents {
  final List<MessageHtmlNode> nodes;

  /// The images the document of the HTML shows, wherever in it they are.
  final List<MessageHtmlImage> images;

  const MessageHtmlContents({required this.nodes, this.images = const []});

  factory MessageHtmlContents.fromJson(JsonMap json) => MessageHtmlContents(
    nodes: List.unmodifiable(
      (json['nodes'] as List<Object?>).map(MessageHtmlNode.fromJson),
    ),
    images: switch (json['images']) {
      final List<Object?> images => List.unmodifiable(
        images.map((image) => MessageHtmlImage.fromJson(image as JsonMap)),
      ),
      _ => const [],
    },
  );
}

/// An `<img>` with an `mxc://` source.
class MessageHtmlImage {
  final String url;
  final String alt;
  final bool isEmoticon;

  const MessageHtmlImage({
    required this.url,
    required this.alt,
    this.isEmoticon = false,
  });

  factory MessageHtmlImage.fromJson(JsonMap json) => MessageHtmlImage(
    url: json.string('url'),
    alt: json.string('alt'),
    isEmoticon: json.booleanOrNull('isEmoticon') ?? false,
  );
}
