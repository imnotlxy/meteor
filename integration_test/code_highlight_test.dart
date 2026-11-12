import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/theme/code_colors.dart';

import 'support/scenario.dart';

void main() {
  scenario('code blocks that name a language are highlighted', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Snippets', invite: [me]);
    await me.join(room);
    await friend.sendEvent(room, 'm.room.message', {
      'msgtype': 'm.text',
      'body': '```py\ndef greet():\n    return "hi"\n```',
      'format': 'org.matrix.custom.html',
      'formatted_body':
          '<pre><code class="language-py">def greet():\n'
          '    return "hi"\n</code></pre>',
    });

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'treatMessagesAsMarkdown': true},
    );
    await app.tap(find.text('Snippets'));
    await app.waitFor(_keyword('def', ofBubbleWithLightText: false));

    await app.enterText(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.byType(TextField),
      ),
      '```rust\nfn main() {}\n```',
    );
    await app.tap(find.byTooltip('Send message'));
    await friend.waitForEvent(room, (event) {
      final content = event['content'] as Map<String, Object?>;
      final html = content['formatted_body'] as String?;
      return html != null && html.contains('<code class="language-rust">');
    });
    await app.waitFor(_keyword('fn', ofBubbleWithLightText: true));
    await app.shot('highlighted');
  });
}

/// Message text in which [word] has the keyword color of a bubble whose own
/// text is light or dark.
Finder _keyword(String word, {required bool ofBubbleWithLightText}) {
  return find.descendant(
    of: find.byType(ChatRoomPage),
    matching: find.byElementPredicate((element) {
      final widget = element.widget;
      if (widget is! RichText) return false;
      final colors = CodeColors.of(element);
      final palette = ofBubbleWithLightText ? colors.onDark : colors.onLight;
      var isKeyword = false;
      widget.text.visitChildren((span) {
        isKeyword =
            span is TextSpan &&
            span.text == word &&
            span.style?.color == palette.keyword;
        return !isKeyword;
      });
      return isKeyword;
    }),
  );
}
