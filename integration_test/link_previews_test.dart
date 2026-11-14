import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/bubble/link_preview_card.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/scenario.dart';
import 'support/web_pages.dart';

/// A small picture for the page, which the homeserver stores as its
/// `og:image`.
final _picture = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAABlklEQVR4nA3L0QBAIQxA0RCG'
  'EMIQhjCEEIYwhBBC2McFCCGEEEJ47/yf1hrS6A1tWMMboxGNbMzGalRjN07jNl6jNUGELqhg'
  'ggtDCCGFKSyhhC0c4QpP/tCRTu9oxzreGZ3oZGd2Vqc6u3M6t/P6HxRRuqKKKa4MJZRUprKU'
  'UrZylKs8/YMhRjfUMMONYYSRxjSWUcY2jnGNZ39wxOmOOua4M5xw0pnOcsrZznGu8/wPAxn0'
  'gQ5s4IMxiEEO5mANarAHZ3AHb/whkKAHGljgwQgiyGAGK6hgBye4wYs/JJL0RBNLPBlJJJnM'
  'ZCWV7OQkN3n5h4lM+kQnNvHJmMQkJ3OyJjXZkzO5kzf/sJBFX+jCFr4Yi1jkYi7WohZ7cRZ3'
  '8dYfCil6oYUVXowiiixmsYoqdnGKW7z6w0Y2faMb2/hmbGKTm7lZm9rszdnczdt/OMihH/Rg'
  'Bz+MQxzyMA/rUId9OId7eOcPF7n0i17s4pdxiUte5mVd6rIv53Iv7/7hIY/+0Ic9/DEe8cjH'
  'fKxHPfbjPO7jPT74o6QQdaP0PQAAAABJRU5ErkJggg==',
);

/// A page about a rocket launch, with [path] in its title, a description
/// and [picture].
List<int> _page(String path, String picture) => utf8.encode('''
<!doctype html>
<html><head>
<meta property="og:title" content="Rocket launch$path">
<meta property="og:description" content="A rocket goes up from the pad.">
<meta property="og:image" content="$picture">
</head><body>Rocket</body></html>''');

void main() {
  scenario('a link in an unencrypted room shows a preview card, and one in '
      'an encrypted room does not by default', (scenario) async {
    final site = scenario.homeserver.pages;
    final picture = site.url('/picture.png');
    await site.serve('/picture.png', ContentType('image', 'png'), _picture);
    for (final path in ['/first', '/second', '/secret']) {
      await site.serve(path, ContentType.html, _page(path, picture));
    }
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final open = await friend.createRoom('Launches', invite: [me]);
    await me.join(open);
    final secret = await friend.createRoom('Secrets', invite: [me]);
    await friend.enableEncryption(secret);
    await me.join(secret);
    await friend.sendText(secret, 'Quiet: ${site.url('/secret')}');
    await friend.sendText(open, 'Local: http://127.0.0.1:8008/admin');
    await friend.sendText(open, 'Look: ${site.url('/first')}');

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Launches'));
    await app.waitFor(find.text('Rocket launch/first'));
    expect(find.text('A rocket goes up from the pad.'), findsOneWidget);
    expect(find.text(WebPages.host), findsOneWidget);
    await app.shot('card');

    await app.tap(find.text('Secrets'));
    await app.waitFor(
      find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.textContaining('Quiet:'),
      ),
    );
    expect(find.byType(LinkPreviewCard), findsNothing);
    // A page linked to after the encrypted room's message was on screen
    // being previewed shows that the app had its turn to ask about the
    // first one.
    await friend.sendText(open, 'Again: ${site.url('/second')}');
    await app.tap(find.text('Launches'));
    await app.waitFor(find.text('Rocket launch/second'));

    final previewsAsked = scenario.homeserver.requests.fromApp(
      pathEnding: '/preview_url',
    );
    expect(
      previewsAsked.where(
        (request) =>
            request.query.contains('secret') ||
            request.query.contains('127.0.0.1'),
      ),
      isEmpty,
    );
    expect(previewsAsked, hasLength(2));
    expect(await site.asked(), isNot(contains('/secret')));
    expect(find.byType(LinkPreviewCard), findsNWidgets(2));
  });
}
