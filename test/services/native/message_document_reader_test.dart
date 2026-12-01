import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/message_document.dart';
import 'package:meteor/models/message_html_node.dart';
import 'package:meteor/services/native/message_document_reader.dart';

/// The size limit of an event, which is the budget of
/// `native/meteor-rules/src/html_budget.rs` for the bytes of HTML.
const _maxBytes = 65536;

String? _textOf(MessageDocumentData? document) =>
    switch (document?.blocks.single) {
      MessageTextBlock(:final markup) => markup.text,
      _ => null,
    };

void main() {
  test('HTML is read into its document and into its nodes and images', () {
    const html = '<b>a</b><img src="mxc://localhost/a" alt=":a:">';

    final document = readMessageDocument(html)!;
    final contents = readMessageHtmlContents(html)!;

    expect(_textOf(document), 'a￼');
    expect(document.styles.single.bold, isTrue);
    expect(contents.nodes, hasLength(2));
    expect((contents.nodes.first as MessageHtmlElement).name, 'b');
    expect(contents.images.single.url, 'mxc://localhost/a');
    expect(contents.images.single.alt, ':a:');
    expect(contents.images.single.isEmoticon, isTrue);
  });

  test('HTML longer than an event is refused', () {
    expect(readMessageDocument('x' * _maxBytes), isNotNull);
    expect(readMessageDocument('x' * (_maxBytes + 1)), isNull);
    expect(readMessageHtmlContents('x' * _maxBytes), isNotNull);
    expect(readMessageHtmlContents('x' * (_maxBytes + 1)), isNull);
  });

  test('HTML with more code units than an event has bytes is not handed to '
      'Rust', () {
    final reads = messageHtmlReads;

    expect(readMessageHtmlContents('x' * (_maxBytes + 1)), isNull);
    expect(readMessageDocument('汉' * (_maxBytes + 1)), isNull);
    expect(messageHtmlReads, reads);

    expect(readMessageHtmlContents('x' * _maxBytes), isNotNull);
    expect(messageHtmlReads, reads + 1);
  });

  test('HTML that only its encoding makes too long is not handed to Rust', () {
    final reads = messageHtmlReads;
    final characters = '汉' * (_maxBytes ~/ 2);
    expect(characters.length, lessThan(_maxBytes));

    expect(readMessageHtmlContents(characters), isNull);
    expect(readMessageDocument(characters), isNull);
    expect(messageHtmlReads, reads);
  });

  group('The length of HTML is counted in UTF-8 bytes', () {
    test('three for a Chinese character', () {
      final characters = '汉' * (_maxBytes ~/ 3);
      expect(utf8.encode('${characters}a'), hasLength(_maxBytes));

      expect(readMessageDocument('${characters}a'), isNotNull);
      expect(readMessageDocument('${characters}ab'), isNull);
      expect(readMessageDocument('a$characters汉'), isNull);
      expect(readMessageHtmlContents('${characters}a'), isNotNull);
      expect(readMessageHtmlContents('${characters}ab'), isNull);
    });

    test('two for an accented letter', () {
      final letters = 'é' * (_maxBytes ~/ 2);
      expect(utf8.encode(letters), hasLength(_maxBytes));

      expect(readMessageDocument(letters), isNotNull);
      expect(readMessageDocument('${letters}a'), isNull);
    });

    test('four for an emoji, which is two code units', () {
      final emoji = '😀' * (_maxBytes ~/ 4);
      expect(utf8.encode(emoji), hasLength(_maxBytes));

      expect(readMessageDocument(emoji), isNotNull);
      expect(readMessageDocument('${emoji}a'), isNull);
      expect(readMessageDocument('a$emoji'), isNull);
    });

    test('three for half an emoji, which is read as a replacement', () {
      const half = '\uD83D';
      final halves = half * (_maxBytes ~/ 3);
      expect(utf8.encode('${halves}a'), hasLength(_maxBytes));

      expect(_textOf(readMessageDocument('a${half}b')), 'a�b');
      expect(_textOf(readMessageDocument('\uDE00\uD83D')), '��');
      expect(readMessageDocument('${halves}a'), isNotNull);
      expect(readMessageDocument('${halves}ab'), isNull);
    });
  });

  test('offsets count the code units of the text as Dart has it', () {
    final document = readMessageDocument('😀汉 <b>é</b>')!;
    final markup = (document.blocks.single as MessageTextBlock).markup;

    expect(markup.text, '😀汉 é');
    expect(markup.text.substring(markup.runs.single.start), 'é');
    expect(markup.runs.single.end, markup.text.length);
  });
}
