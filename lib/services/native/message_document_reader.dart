/// Has Rust read message HTML, which Dart never parses: into its elements
/// and text for the composer (`meteor_message_html_contents` in
/// `native/hub/src/ffi/mod.rs`), and for tests into the document a bubble
/// lays out (`meteor_message_document`).
///
/// These answer at once, on the thread that asks. Nothing that is reached
/// while a frame is built may call them: a message brings its document.
@DefaultAsset('package:meteor/hub')
library;

import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_document.dart';
import 'package:meteor/models/message_html_node.dart';

@Native<Size Function()>(symbol: 'meteor_message_html_max_bytes')
external int _messageHtmlMaxBytes();

@Native<Pointer<Utf8> Function(Pointer<Uint8>, Size)>(
  symbol: 'meteor_message_document',
)
external Pointer<Utf8> _messageDocument(Pointer<Uint8> html, int length);

@Native<Pointer<Utf8> Function(Pointer<Uint8>, Size)>(
  symbol: 'meteor_message_html_contents',
)
external Pointer<Utf8> _messageHtmlContents(Pointer<Uint8> html, int length);

@Native<Void Function(Pointer<Utf8>)>(symbol: 'meteor_string_free')
external void _freeString(Pointer<Utf8> string);

/// The most bytes of HTML Rust reads, which is its to say.
final int _maxBytes = _messageHtmlMaxBytes();

/// How often HTML was handed to Rust so far, for tests to tell that a step
/// has it read only once, or not at all.
@visibleForTesting
int messageHtmlReads = 0;

/// The document of [html], or null when it is over the budget Rust reads
/// message HTML within. [html] is laid out as it is, so it has to be
/// sanitized. Only for tests, which lay out HTML they wrote themselves: the
/// HTML of a message comes with its document.
@visibleForTesting
MessageDocumentData? readMessageDocument(String html) =>
    switch (_read(_messageDocument, html)) {
      final JsonMap document => MessageDocumentData.fromJson(document),
      _ => null,
    };

/// The elements and text of [html] and the images it shows, or null when it
/// is over that budget. What turns a message back into the text its
/// composer edits reads these. [html] need not be sanitized, as none of it
/// is shown as HTML.
MessageHtmlContents? readMessageHtmlContents(String html) =>
    switch (_read(_messageHtmlContents, html)) {
      final JsonMap contents => MessageHtmlContents.fromJson(contents),
      _ => null,
    };

/// What [read] answers for [html] as decoded JSON, or null for its null.
/// HTML that is too long is not handed over: a string takes at least as
/// many bytes as it has code units, so most of it is turned down by its
/// length, before any of it is copied.
Object? _read(
  Pointer<Utf8> Function(Pointer<Uint8> html, int length) read,
  String html,
) {
  if (html.length > _maxBytes) {
    return null;
  }
  final encoded = utf8.encode(html);
  if (encoded.length > _maxBytes) {
    return null;
  }
  final bytes = malloc<Uint8>(encoded.isEmpty ? 1 : encoded.length);
  Pointer<Utf8> result = nullptr;
  try {
    bytes.asTypedList(encoded.length).setAll(0, encoded);
    messageHtmlReads++;
    result = read(bytes, encoded.length);
    return result == nullptr ? null : jsonDecode(result.toDartString());
  } finally {
    if (result != nullptr) {
      _freeString(result);
    }
    malloc.free(bytes);
  }
}
