import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/services/native/message_document_reader.dart';

/// Has Rust read the HTML that the tests of a file lay out without a
/// message it came with, as it reads the HTML of every message before the
/// app shows it. The app itself reads none while it lays out, so without
/// this such HTML is shown as plain text.
void readHtmlWithoutDocuments() {
  setUpAll(() {
    MessageDocumentCache.instance.readerForTesting = readMessageDocument;
  });
  tearDownAll(() {
    MessageDocumentCache.instance.readerForTesting = null;
  });
}
