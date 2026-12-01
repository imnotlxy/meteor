/// Turns a received `formatted_body` back into an editable [FormattedText],
/// so that editing a formatted message keeps its formatting.
///
/// Only the markup the composer can produce is understood. Custom emoticons
/// come back as their `:shortcode:` alt text. Anything else (lists,
/// headings, other images, …) makes the import fail, as does HTML over the
/// budget Rust reads it within, and the caller falls back to the plain-text
/// body.
library;

import 'package:meta/meta.dart';
import 'package:meteor/models/message_html_node.dart';
import 'package:meteor/services/native/message_document_reader.dart';

import 'formatted_text.dart';
import 'message_html.dart';

@immutable
class ImportedMessage {
  const ImportedMessage({
    required this.text,
    required this.mentions,
    this.images = const [],
  });

  /// The editable text; mentions appear as `@displayName`.
  final FormattedText text;
  final List<MentionTarget> mentions;

  /// The images the HTML shows, which Rust reads along with its markup so
  /// that the composer knows the emoticons of what it edits without having
  /// the HTML read a second time.
  final List<MessageHtmlImage> images;
}

/// What was read of a formatted body: the [message] its composer can edit,
/// or none when it uses markup the composer cannot write, and the [images]
/// it shows either way.
typedef ImportedHtml = ({
  ImportedMessage? message,
  List<MessageHtmlImage> images,
});

/// Parses [html], or returns null when it uses unsupported markup.
ImportedMessage? importFormattedBody(String? html) => importHtml(html).message;

/// Has Rust read [html], once, and makes of it what the composer edits.
ImportedHtml importHtml(String? html) {
  if (html == null || html.trim().isEmpty) {
    return (message: null, images: const []);
  }
  final contents = readMessageHtmlContents(html);
  if (contents == null) {
    return (message: null, images: const []);
  }
  return (message: _HtmlImporter(contents).run(), images: contents.images);
}

final RegExp _matrixToPattern = RegExp(
  r'^https://matrix\.to/#/([^/?#]+)$',
  caseSensitive: false,
);

const String _languageClass = 'language-';

final RegExp _asciiWhitespace = RegExp(r'[ \t\n\r\f]+');

class _OpenElement {
  _OpenElement(
    this.tag,
    this.start, {
    this.format,
    this.url,
    this.reason,
    this.isLiteral = false,
    this.mentionUserId,
  });

  /// The language of a `pre`, known once its `code` is reached.
  String? language;

  final String tag;
  final int start;
  final TextFormat? format;
  final String? url;
  final String? reason;
  final bool isLiteral;
  final String? mentionUserId;
}

class _HtmlImporter {
  _HtmlImporter(this.contents);

  final MessageHtmlContents contents;
  String _text = '';
  final List<_OpenElement> _stack = [];
  final List<FormatSpan> _spans = [];
  final List<MentionTarget> _mentions = [];
  int _pendingNewlines = 0;
  bool _atBlockStart = true;
  int _preDepth = 0;

  ImportedMessage? run() {
    if (!_visitAll(contents.nodes)) return null;

    var end = _text.length;
    while (end > 0 && _text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    return ImportedMessage(
      text: FormattedText(_text.substring(0, end), _spans),
      mentions: List.unmodifiable(_mentions),
      images: contents.images,
    );
  }

  /// Returns false for markup that cannot be represented.
  bool _visitAll(List<MessageHtmlNode> nodes) => nodes.every(_visit);

  bool _visit(MessageHtmlNode node) {
    switch (node) {
      case MessageHtmlText(:final text):
        _appendText(text);
        return true;
      case MessageHtmlElement(name: 'mx-reply'):
        return true;
      case MessageHtmlElement(:final name, :final attributes, :final children):
        final depth = _stack.length;
        if (!_open(name, attributes) || !_visitAll(children)) {
          return false;
        }
        if (_stack.length > depth) _finish(_stack.removeLast());
        return true;
    }
  }

  bool _open(String name, Map<String, String> attributes) {
    switch (name) {
      case 'br':
        _flushPendingNewlines();
        _text += '\n';
        _atBlockStart = false;
        return true;
      case 'p':
        _ensureTrailingNewlines(_atBlockStart ? _pendingNewlines : 2);
        _stack.add(_OpenElement(name, _text.length));
      case 'blockquote':
        _ensureTrailingNewlines(_pendingNewlines > 1 ? _pendingNewlines : 1);
        _atBlockStart = true;
        _stack.add(
          _OpenElement(
            name,
            _text.length,
            format: TextFormat.quote,
            isLiteral: attributes.containsKey(literalQuoteAttribute),
          ),
        );
      case 'pre':
        _ensureTrailingNewlines(_pendingNewlines > 1 ? _pendingNewlines : 1);
        _atBlockStart = true;
        _preDepth++;
        _stack.add(_OpenElement(name, _text.length, format: TextFormat.code));
      case 'code':
        final block = _preDepth > 0 ? _stack.lastOrNull : null;
        if (block != null && block.tag == 'pre') {
          block.language ??= _codeLanguage(attributes['class']);
        }
        _stack.add(
          _OpenElement(
            name,
            _text.length,
            format: _preDepth > 0 ? null : TextFormat.code,
          ),
        );
      case 'strong' || 'b':
        _stack.add(_OpenElement(name, _text.length, format: TextFormat.bold));
      case 'em' || 'i':
        _stack.add(_OpenElement(name, _text.length, format: TextFormat.italic));
      case 'u' || 'ins':
        _stack.add(
          _OpenElement(name, _text.length, format: TextFormat.underline),
        );
      case 'del' || 's' || 'strike':
        _stack.add(
          _OpenElement(name, _text.length, format: TextFormat.strikethrough),
        );
      case 'img':
        final alt = attributes['alt'];
        if (!attributes.containsKey('data-mx-emoticon') || alt == null) {
          return false;
        }
        _appendText(alt);
        return true;
      case 'span':
        final reason = attributes['data-mx-spoiler']?.trim();
        if (reason == null) return false;
        _stack.add(
          _OpenElement(
            name,
            _text.length,
            format: TextFormat.spoiler,
            reason: reason.isEmpty ? null : reason,
          ),
        );
      case 'a':
        final href = attributes['href'];
        if (href == null) return false;
        final mentionUserId = _mentionUserId(href);
        if (mentionUserId != null) {
          _appendText('@');
          _stack.add(
            _OpenElement(name, _text.length, mentionUserId: mentionUserId),
          );
        } else {
          _stack.add(
            _OpenElement(
              name,
              _text.length,
              format: TextFormat.link,
              url: href,
            ),
          );
        }
      default:
        return false;
    }
    return true;
  }

  void _finish(_OpenElement element) {
    switch (element.tag) {
      case 'pre':
        _preDepth--;
        if (_text.length > element.start && _text.endsWith('\n')) {
          _text = _text.substring(0, _text.length - 1);
        }
        _pendingNewlines = 1;
      case 'blockquote':
        _pendingNewlines = 1;
      case 'p':
        _pendingNewlines = _pendingNewlines > 1 ? _pendingNewlines : 1;
    }

    var end = _text.length;
    while (end > element.start && _text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    final mentionUserId = element.mentionUserId;
    if (mentionUserId != null) {
      final displayName = _text.substring(element.start, end);
      if (displayName.isNotEmpty) {
        _mentions.add(
          MentionTarget(userId: mentionUserId, displayName: displayName),
        );
      }
      return;
    }
    final format = element.format;
    if (format != null && element.start < end) {
      _spans.add(
        FormatSpan(
          format,
          element.start,
          end,
          url: element.url,
          reason: element.reason,
          isLiteral: element.isLiteral,
          language: element.language,
        ),
      );
    }
  }

  void _appendText(String text) {
    var value = text;
    if (_preDepth == 0) {
      if (value.trim().isEmpty && value.contains('\n')) return;
      value = value.replaceAll('\n', ' ');
    }
    if (value.isEmpty) return;
    _flushPendingNewlines();
    _text += value;
    _atBlockStart = false;
  }

  void _flushPendingNewlines() {
    _ensureTrailingNewlines(_pendingNewlines);
  }

  void _ensureTrailingNewlines(int count) {
    _pendingNewlines = 0;
    if (_text.isEmpty) return;
    var existing = 0;
    while (existing < count &&
        existing < _text.length &&
        _text.codeUnitAt(_text.length - 1 - existing) == 0x0a) {
      existing++;
    }
    _text += '\n' * (count - existing);
  }

  /// What follows `language-` in the first such class, as the timeline reads
  /// it.
  String? _codeLanguage(String? classes) {
    if (classes == null) return null;
    for (final name in classes.split(_asciiWhitespace)) {
      if (!name.startsWith(_languageClass)) continue;
      final language = name.substring(_languageClass.length);
      return codeLanguagePattern.hasMatch(language) ? language : null;
    }
    return null;
  }

  String? _mentionUserId(String href) {
    final identifier = _matrixToPattern.firstMatch(href)?.group(1);
    if (identifier == null) return null;
    final decoded = Uri.decodeComponent(identifier);
    return decoded.startsWith('@') ? decoded : null;
  }
}
