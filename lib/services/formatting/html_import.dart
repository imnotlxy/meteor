/// Turns a received `formatted_body` back into an editable [FormattedText],
/// so that editing a formatted message keeps its formatting.
///
/// Only the markup the composer can produce is understood. Custom emoticons
/// come back as their `:shortcode:` alt text. Anything else (lists,
/// headings, other images, …) makes the import fail, and the caller falls
/// back to the plain-text body.
library;

import 'package:meta/meta.dart';

import 'formatted_text.dart';
import 'message_html.dart';

@immutable
class ImportedMessage {
  const ImportedMessage({required this.text, required this.mentions});

  /// The editable text; mentions appear as `@displayName`.
  final FormattedText text;
  final List<MentionTarget> mentions;
}

/// Parses [html], or returns null when it uses unsupported markup.
ImportedMessage? importFormattedBody(String? html) {
  if (html == null || html.trim().isEmpty) return null;
  return _HtmlImporter(html).run();
}

final RegExp _matrixToPattern = RegExp(
  r'^https://matrix\.to/#/([^/?#]+)$',
  caseSensitive: false,
);

class _OpenElement {
  _OpenElement(
    this.tag,
    this.start, {
    this.format,
    this.url,
    this.reason,
    this.mentionUserId,
  });

  final String tag;
  final int start;
  final TextFormat? format;
  final String? url;
  final String? reason;
  final String? mentionUserId;
}

class _HtmlImporter {
  _HtmlImporter(this.html);

  final String html;
  String _text = '';
  final List<_OpenElement> _stack = [];
  final List<FormatSpan> _spans = [];
  final List<MentionTarget> _mentions = [];
  int _pendingNewlines = 0;
  bool _atBlockStart = true;
  int _preDepth = 0;
  int _replyDepth = 0;

  ImportedMessage? run() {
    var index = 0;
    while (index < html.length) {
      if (html.codeUnitAt(index) == 0x3c) {
        final tagEnd = html.indexOf('>', index + 1);
        if (tagEnd < 0) return null;
        if (!_handleTag(html.substring(index + 1, tagEnd))) return null;
        index = tagEnd + 1;
      } else {
        final nextTag = html.indexOf('<', index);
        final end = nextTag < 0 ? html.length : nextTag;
        if (_replyDepth == 0) {
          _appendText(_decodeEntities(html.substring(index, end)));
        }
        index = end;
      }
    }
    while (_stack.isNotEmpty) {
      _close(_stack.last.tag);
    }

    var end = _text.length;
    while (end > 0 && _text.codeUnitAt(end - 1) == 0x0a) {
      end--;
    }
    return ImportedMessage(
      text: FormattedText(_text.substring(0, end), _spans),
      mentions: List.unmodifiable(_mentions),
    );
  }

  /// Returns false for markup that cannot be represented.
  bool _handleTag(String rawTag) {
    final tag = rawTag.trim();
    if (tag.isEmpty || tag.startsWith('!')) return true;
    final isClosing = tag.startsWith('/');
    final body = isClosing ? tag.substring(1).trim() : tag;
    final name = RegExp(r'^[A-Za-z][A-Za-z0-9-]*')
        .firstMatch(body)
        ?.group(0)
        ?.toLowerCase();
    if (name == null) return false;

    if (name == 'mx-reply') {
      _replyDepth += isClosing ? -1 : 1;
      if (_replyDepth < 0) _replyDepth = 0;
      return true;
    }
    if (_replyDepth > 0) return true;

    if (isClosing) {
      _close(name);
      return true;
    }
    return _open(name, body, selfClosing: body.endsWith('/'));
  }

  bool _open(String name, String body, {required bool selfClosing}) {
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
        _stack.add(_OpenElement(name, _text.length, format: TextFormat.quote));
      case 'pre':
        _ensureTrailingNewlines(_pendingNewlines > 1 ? _pendingNewlines : 1);
        _atBlockStart = true;
        _preDepth++;
        _stack.add(_OpenElement(name, _text.length, format: TextFormat.code));
      case 'code':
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
        final alt = _attribute(body, 'alt');
        if (!RegExp(r'\bdata-mx-emoticon\b').hasMatch(body) || alt == null) {
          return false;
        }
        _appendText(alt);
        return true;
      case 'span':
        final reason = _spoilerReason(body);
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
        final href = _attribute(body, 'href');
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
    if (selfClosing) _close(name);
    return true;
  }

  void _close(String name) {
    final index = _stack.lastIndexWhere((element) => element.tag == name);
    if (index < 0) return;
    while (_stack.length > index) {
      final element = _stack.removeLast();
      _finish(element);
    }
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

  String? _mentionUserId(String href) {
    final identifier = _matrixToPattern.firstMatch(href)?.group(1);
    if (identifier == null) return null;
    final decoded = Uri.decodeComponent(identifier);
    return decoded.startsWith('@') ? decoded : null;
  }

  /// The `data-mx-spoiler` value, empty for a spoiler without reason, or null
  /// when [body] is not a spoiler.
  String? _spoilerReason(String body) {
    final match = RegExp(
      r'''(?:^|\s)data-mx-spoiler(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?''',
      caseSensitive: false,
    ).firstMatch(body);
    if (match == null) return null;
    final value = match.group(1) ?? match.group(2) ?? match.group(3) ?? '';
    return _decodeEntities(value).trim();
  }

  String? _attribute(String body, String attribute) {
    final match = RegExp(
      '\\b$attribute\\s*=\\s*(?:"([^"]*)"|\'([^\']*)\')',
      caseSensitive: false,
    ).firstMatch(body);
    final value = match?.group(1) ?? match?.group(2);
    return value == null ? null : _decodeEntities(value);
  }
}

final RegExp _entityPattern = RegExp(r'&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);');

String _decodeEntities(String text) {
  return text.replaceAllMapped(_entityPattern, (match) {
    final entity = match.group(1)!;
    if (entity.startsWith('#x') || entity.startsWith('#X')) {
      final code = int.tryParse(entity.substring(2), radix: 16);
      return code == null ? match.group(0)! : String.fromCharCode(code);
    }
    if (entity.startsWith('#')) {
      final code = int.tryParse(entity.substring(1));
      return code == null ? match.group(0)! : String.fromCharCode(code);
    }
    return switch (entity) {
      'amp' => '&',
      'lt' => '<',
      'gt' => '>',
      'quot' => '"',
      'apos' => "'",
      'nbsp' => '\u00a0',
      _ => match.group(0)!,
    };
  });
}
