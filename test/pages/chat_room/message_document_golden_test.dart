import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/message_html_node.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/services/native/message_document_reader.dart';

/// Message HTML with what the parser the app had in Dart made of it, before
/// Rust came to read it: one message to a line, everything the widgets lay
/// out without what is false, null or empty.
const _goldenPath = 'test/pages/chat_room/message_documents_golden.json';

void main() {
  final golden = (jsonDecode(File(_goldenPath).readAsStringSync()) as List)
      .cast<Map<String, Object?>>();

  test('Rust reads message HTML into the documents Dart parsed it into', () {
    final differing = <String>[];
    for (final entry in golden) {
      final html = entry['html']! as String;
      // Compared as text: `equals` gives up a hundred levels down.
      final parsed = jsonEncode(entry['document']);
      final read = jsonEncode(switch (readMessageDocument(html)) {
        final document? => describeMessageDocumentForTesting(document),
        null => null,
      });
      if (read != parsed) {
        differing.add('${jsonEncode(html)}\n  dart: $parsed\n  rust: $read');
      }
    }
    expect(golden, hasLength(greaterThan(400)));
    expect(differing, isEmpty, reason: differing.join('\n'));
  });

  test('the images read along with the nodes of HTML are those of its '
      'document', () {
    // What turns a message back into the content of its composer knows the
    // emoticons from these, where it once laid out the document for them.
    List<String> imagesIn(Object? described) => switch (described) {
      final List<Object?> items => items.expand(imagesIn).toList(),
      final Map<String, Object?> fields => [
        for (final MapEntry(:key, :value) in fields.entries)
          if (key == 'inlineImages')
            for (final image in (value! as List).cast<Map<String, Object?>>())
              jsonEncode([
                image['url'],
                image['alt'] ?? '',
                image['isEmoticon'] ?? false,
              ])
          else
            ...imagesIn(value),
      ],
      _ => const [],
    };

    var images = 0;
    for (final entry in golden) {
      final html = entry['html']! as String;
      final laidOut = imagesIn(entry['document'])..sort();
      final read = [
        for (final image
            in readMessageHtmlContents(html)?.images ??
                const <MessageHtmlImage>[])
          jsonEncode([image.url, image.alt, image.isEmoticon]),
      ]..sort();

      expect(read, laidOut, reason: html);
      images += read.length;
    }
    expect(images, greaterThan(20));
  });
}
