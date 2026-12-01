import 'package:meteor/models/json.dart';

/// The HTML of a message as a bubble lays it out, decoded from
/// `MessageDocumentData` in `native/meteor-dto/src/message_document.rs`.
/// Rust reads the HTML; the offsets it gives index the text as Dart does.
/// What many runs share is in the tables here once, and they point into
/// them, so that a document grows no faster than its HTML.
class MessageDocumentData {
  /// A single [MessageTextBlock] unless the message has tables, `<details>`
  /// or quotes that need a widget of their own.
  final List<MessageBlockData> blocks;

  /// Each formatting a run of this document has, whichever block it is in.
  final List<MessageStyleData> styles;

  /// Each `<a>` that text of this document is in, with the ones around it.
  final List<MessageAnchorData> anchors;

  /// Each `href` and each language of a code block, once.
  final List<String> strings;

  const MessageDocumentData(
    this.blocks, {
    this.styles = const [],
    this.anchors = const [],
    this.strings = const [],
  });

  factory MessageDocumentData.fromJson(JsonMap json) => MessageDocumentData(
    _blocks(json['blocks']),
    styles: _list(json['styles'], MessageStyleData.fromJson),
    anchors: _list(json['anchors'], MessageAnchorData.fromJson),
    strings: switch (json['strings']) {
      final List<Object?> strings => List.unmodifiable(strings.cast<String>()),
      _ => const [],
    },
  );
}

List<MessageBlockData> _blocks(Object? json) => List.unmodifiable(
  (json as List<Object?>).map(
    (block) => MessageBlockData.fromJson(block as JsonMap),
  ),
);

/// The document of an emote with room for its sender, decoded from
/// `MessageEmoteDocumentData` in `native/meteor-dto/src/message_document.rs`.
/// Rust words no text, so it leaves one character at the start of the first
/// block for what Dart writes there.
class MessageEmoteDocumentData {
  final MessageDocumentData document;

  /// Whether the message's own text goes on right behind the sender, in
  /// which case HTML makes one space of the white space where they meet.
  final bool joinsText;

  const MessageEmoteDocumentData(this.document, {this.joinsText = false});

  factory MessageEmoteDocumentData.fromJson(JsonMap json) =>
      MessageEmoteDocumentData(
        MessageDocumentData.fromJson(json['document'] as JsonMap),
        joinsText: json.booleanOrNull('joinsText') ?? false,
      );

  /// The document of the emote's HTML with [sender] written into it where
  /// the line of an emote has it, as if the HTML had been read with it.
  /// Written out when it is first read: a bubble asks for it every time it
  /// is built, and reads it only when the message is not laid out yet.
  MessageDocumentData withSender(String sender) =>
      _EmoteWithSender(this, sender);

  MessageDocumentData _written(String sender) {
    final first = document.blocks.firstOrNull;
    if (first is! MessageTextBlock || first.markup.text.isEmpty) {
      return document;
    }
    final own = first.markup.text.substring(1);
    var written = _asHtmlShowsIt(sender);
    if (joinsText && written.endsWith(' ') && own.startsWith(' ')) {
      written = written.substring(0, written.length - 1);
    }
    // What is at the start stays there; all else lies behind the sender.
    final movedBy = written.length - 1;
    return MessageDocumentData(
      List.unmodifiable([
        MessageTextBlock(first.markup._movedBehind('$written$own', movedBy)),
        ...document.blocks.skip(1),
      ]),
      styles: document.styles,
      anchors: document.anchors,
      strings: document.strings,
    );
  }

  /// [text] as it reads at the start of a line once HTML is through with
  /// it: without the character HTML ignores, and with one space for each
  /// stretch of white space but none in front.
  static String _asHtmlShowsIt(String text) {
    final collapsed = text
        .replaceAll('\u0000', '')
        .replaceAll(_htmlWhiteSpace, ' ');
    return collapsed.startsWith(' ') ? collapsed.substring(1) : collapsed;
  }

  static final RegExp _htmlWhiteSpace = RegExp(r'[ \t\n\r\f]+');
}

class _EmoteWithSender implements MessageDocumentData {
  final MessageEmoteDocumentData _emote;
  final String _sender;

  _EmoteWithSender(this._emote, this._sender);

  late final MessageDocumentData _document = _emote._written(_sender);

  @override
  List<MessageBlockData> get blocks => _document.blocks;

  @override
  List<MessageStyleData> get styles => _document.styles;

  @override
  List<MessageAnchorData> get anchors => _document.anchors;

  @override
  List<String> get strings => _document.strings;
}

sealed class MessageBlockData {
  const MessageBlockData();

  factory MessageBlockData.fromJson(JsonMap json) => switch (json) {
    {'text': final JsonMap markup} => MessageTextBlock(
      MessageMarkupData.fromJson(markup),
    ),
    {'table': final JsonMap table} => MessageTableBlock.fromJson(table),
    {'quote': final List<Object?> quote} => MessageQuoteBlock(_blocks(quote)),
    {'details': final JsonMap details} => MessageDetailsBlock.fromJson(details),
    _ => throw FormatException('Unknown message block', json),
  };
}

final class MessageTextBlock extends MessageBlockData {
  final MessageMarkupData markup;

  const MessageTextBlock(this.markup);
}

final class MessageTableBlock extends MessageBlockData {
  final List<List<MessageTableCellData>> rows;
  final int columnCount;

  const MessageTableBlock({required this.rows, required this.columnCount});

  factory MessageTableBlock.fromJson(JsonMap json) => MessageTableBlock(
    rows: List.unmodifiable(
      (json['rows'] as List<Object?>).map(
        (row) => List<MessageTableCellData>.unmodifiable(
          (row as List<Object?>).map(
            (cell) => MessageTableCellData.fromJson(cell as JsonMap),
          ),
        ),
      ),
    ),
    columnCount: json.integer('columnCount'),
  );
}

final class MessageQuoteBlock extends MessageBlockData {
  final List<MessageBlockData> body;

  const MessageQuoteBlock(this.body);
}

final class MessageDetailsBlock extends MessageBlockData {
  /// Tells this `<details>` from the others of its message by its content.
  final String identity;

  /// Null without a `<summary>` that has text.
  final MessageMarkupData? summary;
  final List<MessageBlockData> body;

  const MessageDetailsBlock({
    required this.identity,
    required this.summary,
    required this.body,
  });

  factory MessageDetailsBlock.fromJson(JsonMap json) => MessageDetailsBlock(
    identity: json.string('identity'),
    summary: switch (json.mapOrNull('summary')) {
      final summary? => MessageMarkupData.fromJson(summary),
      null => null,
    },
    body: _blocks(json['body']),
  );
}

enum MessageCellAlignment { left, center, right }

class MessageTableCellData {
  final MessageMarkupData markup;
  final bool isHeader;

  /// The column alignment of a Markdown table; null follows the text.
  final MessageCellAlignment? align;

  const MessageTableCellData({
    required this.markup,
    this.isHeader = false,
    this.align,
  });

  factory MessageTableCellData.fromJson(JsonMap json) => MessageTableCellData(
    markup: MessageMarkupData.fromJson(json['markup'] as JsonMap),
    isHeader: json.booleanOrNull('isHeader') ?? false,
    align: enumFromJsonOrNull(
      MessageCellAlignment.values,
      json.stringOrNull('align'),
    ),
  );
}

/// Text drawn as one paragraph, with what applies to which part of it.
class MessageMarkupData {
  final String text;
  final List<MessageRunData> runs;
  final List<MessageRangeData> quotes;
  final List<MessageCodeBlockData> codeBlocks;
  final List<MessageInlineImageData> images;
  final List<MessageSpoilerData> spoilers;

  /// The offsets of the empty lines `<hr>` dividers are painted on.
  final List<int> rules;
  final List<MessageScriptData> scripts;

  const MessageMarkupData({
    required this.text,
    this.runs = const [],
    this.quotes = const [],
    this.codeBlocks = const [],
    this.images = const [],
    this.spoilers = const [],
    this.rules = const [],
    this.scripts = const [],
  });

  factory MessageMarkupData.fromJson(JsonMap json) => MessageMarkupData(
    text: json.string('text'),
    runs: switch (json['runs']) {
      final List<Object?> runs => List.unmodifiable(
        runs.map((run) => MessageRunData.fromJson(run as List<Object?>)),
      ),
      _ => const [],
    },
    quotes: _list(json['quotes'], MessageRangeData.fromJson),
    codeBlocks: _list(json['codeBlocks'], MessageCodeBlockData.fromJson),
    images: _list(json['images'], MessageInlineImageData.fromJson),
    spoilers: _list(json['spoilers'], MessageSpoilerData.fromJson),
    rules: switch (json['rules']) {
      final List<Object?> rules => List.unmodifiable(rules.cast<int>()),
      _ => const [],
    },
    scripts: _list(json['scripts'], MessageScriptData.fromJson),
  );

  /// This markup with [text] for its text, which is longer by [movedBy] in
  /// place of its first character.
  MessageMarkupData _movedBehind(String text, int movedBy) {
    int moved(int offset) => offset == 0 ? 0 : offset + movedBy;
    return MessageMarkupData(
      text: text,
      runs: List.unmodifiable([
        for (final run in runs)
          MessageRunData(
            start: moved(run.start),
            end: moved(run.end),
            style: run.style,
          ),
      ]),
      quotes: List.unmodifiable([
        for (final quote in quotes)
          MessageRangeData(start: moved(quote.start), end: moved(quote.end)),
      ]),
      codeBlocks: List.unmodifiable([
        for (final block in codeBlocks)
          MessageCodeBlockData(
            start: moved(block.start),
            end: moved(block.end),
            language: block.language,
          ),
      ]),
      images: List.unmodifiable([
        for (final image in images)
          MessageInlineImageData(
            offset: moved(image.offset),
            url: image.url,
            alt: image.alt,
            isEmoticon: image.isEmoticon,
            spoiler: image.spoiler,
          ),
      ]),
      spoilers: List.unmodifiable([
        for (final spoiler in spoilers)
          MessageSpoilerData(
            index: spoiler.index,
            start: moved(spoiler.start),
            end: moved(spoiler.end),
            reason: spoiler.reason,
          ),
      ]),
      rules: List.unmodifiable(rules.map(moved)),
      scripts: List.unmodifiable([
        for (final script in scripts)
          MessageScriptData(
            index: script.index,
            start: moved(script.start),
            end: moved(script.end),
            superscript: script.superscript,
          ),
      ]),
    );
  }
}

/// Rust leaves out the lists that are empty.
List<T> _list<T>(Object? json, T Function(JsonMap) decode) => switch (json) {
  final List<Object?> items => List.unmodifiable(
    items.map((item) => decode(item as JsonMap)),
  ),
  _ => const [],
};

class MessageRangeData {
  final int start;
  final int end;

  const MessageRangeData({required this.start, required this.end});

  factory MessageRangeData.fromJson(JsonMap json) =>
      MessageRangeData(start: json.integer('start'), end: json.integer('end'));
}

/// Text with one formatting throughout, which Rust writes as
/// `[start, end, style]`.
class MessageRunData {
  final int start;
  final int end;

  /// The index of its formatting in [MessageDocumentData.styles].
  final int style;

  const MessageRunData({
    required this.start,
    required this.end,
    required this.style,
  });

  factory MessageRunData.fromJson(List<Object?> json) => MessageRunData(
    start: json[0]! as int,
    end: json[1]! as int,
    style: json[2]! as int,
  );
}

/// The formatting of a run. Rust leaves out what does not apply.
class MessageStyleData {
  final bool bold;
  final bool italic;
  final bool underline;
  final bool strike;
  final bool code;
  final bool quote;

  /// The index in [MessageDocumentData.anchors] of the innermost `<a>`
  /// around the text.
  final int? anchor;
  final int? headingLevel;

  /// The index of the spoiler in [MessageMarkupData.spoilers].
  final int? spoiler;

  /// Whether this is the "(reason)" shown in front of a spoiler.
  final bool spoilerLabel;

  /// `data-mx-color` and `data-mx-bg-color` as `0xRRGGBB`.
  final int? color;
  final int? backgroundColor;

  /// The index of the outermost `<sup>` or `<sub>` around the text.
  final int? script;
  final bool superscript;

  const MessageStyleData({
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.strike = false,
    this.code = false,
    this.quote = false,
    this.anchor,
    this.headingLevel,
    this.spoiler,
    this.spoilerLabel = false,
    this.color,
    this.backgroundColor,
    this.script,
    this.superscript = false,
  });

  factory MessageStyleData.fromJson(JsonMap json) => MessageStyleData(
    bold: json.booleanOrNull('bold') ?? false,
    italic: json.booleanOrNull('italic') ?? false,
    underline: json.booleanOrNull('underline') ?? false,
    strike: json.booleanOrNull('strike') ?? false,
    code: json.booleanOrNull('code') ?? false,
    quote: json.booleanOrNull('quote') ?? false,
    anchor: json.integerOrNull('anchor'),
    headingLevel: json.integerOrNull('headingLevel'),
    spoiler: json.integerOrNull('spoiler'),
    spoilerLabel: json.booleanOrNull('spoilerLabel') ?? false,
    color: json.integerOrNull('color'),
    backgroundColor: json.integerOrNull('backgroundColor'),
    script: json.integerOrNull('script'),
    superscript: json.booleanOrNull('superscript') ?? false,
  );
}

/// An `<a>` with the one it is in.
class MessageAnchorData {
  /// The index of its `href` in [MessageDocumentData.strings]; null
  /// without.
  final int? href;

  /// The index of the `<a>` around this one, which comes before it.
  final int? outer;

  const MessageAnchorData({this.href, this.outer});

  factory MessageAnchorData.fromJson(JsonMap json) => MessageAnchorData(
    href: json.integerOrNull('href'),
    outer: json.integerOrNull('outer'),
  );
}

/// A `<pre>` block.
class MessageCodeBlockData {
  final int start;
  final int end;

  /// The index in [MessageDocumentData.strings] of what its
  /// `<code class="language-…">` calls the language, when the block is
  /// nothing but the text of such an element.
  final int? language;

  const MessageCodeBlockData({
    required this.start,
    required this.end,
    this.language,
  });

  factory MessageCodeBlockData.fromJson(JsonMap json) => MessageCodeBlockData(
    start: json.integer('start'),
    end: json.integer('end'),
    language: json.integerOrNull('language'),
  );
}

/// An `<img>` with an `mxc://` source, which takes one U+FFFC in the text.
class MessageInlineImageData {
  final int offset;
  final String url;
  final String alt;
  final bool isEmoticon;
  final int? spoiler;

  const MessageInlineImageData({
    required this.offset,
    required this.url,
    required this.alt,
    this.isEmoticon = false,
    this.spoiler,
  });

  factory MessageInlineImageData.fromJson(JsonMap json) =>
      MessageInlineImageData(
        offset: json.integer('offset'),
        url: json.string('url'),
        alt: json.string('alt'),
        isEmoticon: json.booleanOrNull('isEmoticon') ?? false,
        spoiler: json.integerOrNull('spoiler'),
      );
}

/// The extent of a `data-mx-spoiler` span within its block.
class MessageSpoilerData {
  final int index;
  final int start;
  final int end;

  /// Empty when the sender gave none, and for the part of a spoiler that
  /// goes on in a later block.
  final String reason;

  const MessageSpoilerData({
    required this.index,
    required this.start,
    required this.end,
    required this.reason,
  });

  factory MessageSpoilerData.fromJson(JsonMap json) => MessageSpoilerData(
    index: json.integer('index'),
    start: json.integer('start'),
    end: json.integer('end'),
    reason: json.string('reason'),
  );
}

/// The text of a `<sup>` or `<sub>`.
class MessageScriptData {
  final int index;
  final int start;
  final int end;
  final bool superscript;

  const MessageScriptData({
    required this.index,
    required this.start,
    required this.end,
    this.superscript = false,
  });

  factory MessageScriptData.fromJson(JsonMap json) => MessageScriptData(
    index: json.integer('index'),
    start: json.integer('start'),
    end: json.integer('end'),
    superscript: json.booleanOrNull('superscript') ?? false,
  );
}
