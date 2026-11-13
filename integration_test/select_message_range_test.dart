import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';

import 'support/scenario.dart';

const _texts = ['Apples', 'Bread', 'Cheese', 'Dates', 'Eggs', 'Flour'];

void main() {
  scenario('dragging over messages selects the run of them to delete', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Groceries', invite: [me]);
    await me.join(room);
    final events = [for (final text in _texts) await me.sendText(room, text)];

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Groceries'));
    Finder bubble(String text) => find.descendant(
      of: find.byType(ChatRoomPage),
      matching: find.textContaining(text, findRichText: true),
    );

    await app.secondaryTap(bubble('Bread'));
    await app.tap(find.text('More'));
    await app.tap(find.text('Select'));
    await app.waitFor(find.text('1 selected'));
    // The messages follow the bottom down while the composer makes way.
    await app.waitUntil(
      'the composer to make way for the selection',
      () => find.byType(ComposeBar).evaluate().isEmpty,
    );

    final cheese = app.rectOf(bubble('Cheese')).center;
    final eggs = app.rectOf(bubble('Eggs')).center;
    await app.dragMouseFrom(cheese, eggs - cheese);
    await app.waitFor(find.text('4 selected'));
    await app.shot('range');

    await app.tap(find.byTooltip('Delete'));
    await app.tap(
      find.descendant(
        of: find.byType(DeleteMessageDialog),
        matching: find.text('Delete'),
      ),
    );

    final deleted = events.sublist(1, 5);
    for (final eventId in deleted) {
      await friend.waitForEvent(room, (event) => _redacts(event) == eventId);
    }
    await app.waitUntil(
      'the deleted messages to leave the timeline',
      () =>
          _texts.sublist(1, 5).every((text) => bubble(text).evaluate().isEmpty),
    );
    expect(bubble('Apples'), findsOneWidget);
    expect(bubble('Flour'), findsOneWidget);
  });
}

/// Where room versions before 11 have it, or where the later ones do.
Object? _redacts(Map<String, Object?> event) {
  if (event['type'] != 'm.room.redaction') {
    return null;
  }
  final content = event['content'] as Map<String, Object?>;
  return event['redacts'] ?? content['redacts'];
}
