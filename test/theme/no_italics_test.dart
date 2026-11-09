import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Italics are reserved for rich text the sender formatted in a message (and
/// its composer); the app's own UI never sets them.
void main() {
  const richTextFiles = {
    'lib/pages/chat_room/message_text/message_text.dart',
    'lib/widgets/formatting_text_field.dart',
  };

  test('only rich message text uses italics', () {
    final offenders = [
      for (final file in Directory('lib').listSync(recursive: true))
        if (file is File &&
            file.path.endsWith('.dart') &&
            !richTextFiles.contains(file.path) &&
            file.readAsStringSync().contains('FontStyle.italic'))
          file.path,
    ];
    expect(offenders, isEmpty);
  });
}
