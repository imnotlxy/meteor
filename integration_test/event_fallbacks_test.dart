import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/actor.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

const _html = 'org.matrix.custom.html';

/// One transparent pixel.
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
  '60e6kgAAAABJRU5ErkJggg==',
);

/// In the chat, as opposed to the preview in the room list.
Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

Map<String, Object?> _contentOf(Map<String, Object?> event) =>
    event['content'] as Map<String, Object?>;

Future<Map<String, Object?>> _sentContent(
  Actor reader,
  String room,
  String type,
  String body,
) async => _contentOf(
  await reader.waitForEvent(
    room,
    (event) => event['type'] == type && _contentOf(event)['body'] == body,
  ),
);

Future<void> _send(MeteorApp app, String text) async {
  await app.enterText(find.widgetWithText(TextField, 'Write a message'), text);
  await app.tap(find.byTooltip('Send message'));
}

/// A message's menu only offers replying and editing once the message is no
/// longer a local echo, which [ack] arriving after it proves.
Future<void> _waitForRemoteEcho(
  MeteorApp app,
  Actor friend,
  String room,
  String ack,
) async {
  await friend.sendText(room, ack);
  await app.waitFor(_bubble(ack));
}

Future<void> _sendSticker(MeteorApp app, String shortcode) async {
  await app.tap(find.byTooltip('Stickers and emoji'));
  await app.tap(find.byTooltip(':$shortcode:'));
}

void main() {
  scenario('other clients can fall back on what the app sends', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Fallbacks', invite: [me]);
    await me.join(room);
    final sticker = await me.uploadMedia(_png, contentType: 'image/png');
    await me.setAccountData('im.ponies.user_emotes', {
      'pack': {'display_name': 'Mine'},
      'images': {
        'described': {
          'url': sticker,
          'body': 'Described',
          'info': {'mimetype': 'image/webp'},
          'usage': ['sticker'],
        },
        'undescribed': {
          'url': sticker,
          'body': 'Undescribed',
          'usage': ['sticker'],
        },
      },
    });

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Fallbacks'));

    await _send(app, 'Before the edit');
    await app.waitFor(_bubble('Before the edit'));
    final message = await _sentContent(
      friend,
      room,
      'm.room.message',
      'Before the edit',
    );
    expect(message['m.mentions'], isEmpty);

    await _send(app, 'Worth a reply');
    await friend.waitForText(room, 'Worth a reply');
    await _waitForRemoteEcho(app, friend, room, 'Both arrived');
    await app.secondaryTap(_bubble('Worth a reply'));
    await app.tap(find.text('Reply'));
    await _send(app, 'A reply to myself');
    final reply = await _sentContent(
      friend,
      room,
      'm.room.message',
      'A reply to myself',
    );
    expect(reply['m.mentions'], isEmpty);

    await app.secondaryTap(_bubble('Both arrived'));
    await app.tap(find.text('Reply'));
    await _send(app, 'A reply to my friend');
    final replyToFriend = await _sentContent(
      friend,
      room,
      'm.room.message',
      'A reply to my friend',
    );
    expect(replyToFriend['m.mentions'], {
      'user_ids': [friend.userId],
    });

    const edited = '1 < 2  &\nsecond line';
    await app.secondaryTap(_bubble('Before the edit'));
    await app.tap(find.text('Edit'));
    await app.enterText(find.widgetWithText(TextField, 'Edit message'), edited);
    await app.tap(find.byTooltip('Save edit'));
    final edit = await _sentContent(
      friend,
      room,
      'm.room.message',
      '* $edited',
    );
    expect(edit['format'], _html);
    expect(edit['formatted_body'], '* 1 &lt; 2  &amp;<br/>second line');
    expect(edit['m.mentions'], isEmpty);
    final newContent = edit['m.new_content']! as Map<String, Object?>;
    expect(newContent['body'], edited);
    expect(newContent['formatted_body'], '1 &lt; 2  &amp;<br/>second line');
    expect(newContent['m.mentions'], isEmpty);

    await _waitForRemoteEcho(app, friend, room, 'Seen the edit');
    expect(_bubble(edited), findsOneWidget);
    await app.shot('edited-plain-text');

    await _sendSticker(app, 'undescribed');
    final undescribed = await _sentContent(
      friend,
      room,
      'm.sticker',
      'Undescribed',
    );
    expect(undescribed['url'], sticker);

    await _sendSticker(app, 'described');
    final described = await _sentContent(
      friend,
      room,
      'm.sticker',
      'Described',
    );
    expect(described['info'], containsPair('mimetype', 'image/webp'));
  });
}
