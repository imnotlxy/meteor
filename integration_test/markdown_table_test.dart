import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';

void main() {
  scenario('a Markdown table goes out as a table and keeps its alignment', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Prices', invite: [me]);
    await me.join(room);

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'treatMessagesAsMarkdown': true},
    );
    await app.tap(find.text('Prices'));
    await app.enterText(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.byType(TextField),
      ),
      'Tickets:\n'
      '| Tour | Length | Price |\n'
      '|---|:---:|---:|\n'
      '| Night sky | 3 h | ¥120.00 |',
    );
    await app.tap(find.byTooltip('Send message'));

    await friend.waitForEvent(room, (event) {
      final content = event['content'] as Map<String, Object?>;
      final html = content['formatted_body'] as String?;
      return html != null &&
          html.contains('<table>') &&
          html.contains('<td align="center">3 h</td>') &&
          html.contains('<td align="right">¥120.00</td>');
    });
    await app.waitFor(
      find.descendant(
        of: find.byType(Table),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is RichText &&
              widget.text.toPlainText() == '¥120.00' &&
              widget.textAlign == TextAlign.right,
        ),
      ),
    );
    await app.shot('table');
  });
}
