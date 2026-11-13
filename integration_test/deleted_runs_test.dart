import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

Finder _inChat(Finder finder) =>
    find.descendant(of: find.byType(ChatRoomPage), matching: finder);

Finder _runOf(int count) =>
    _inChat(find.textContaining('deleted $count messages', findRichText: true));

final _notes = _inChat(
  find.textContaining('deleted a message', findRichText: true),
);

Future<void> _shootLightAndDark(MeteorApp app, String name) async {
  await app.settings.setLanguage(AppLanguage.simplifiedChinese);
  await app.settle();
  await app.shot('$name-zh');
  await app.useTheme(ThemeMode.dark, Brightness.dark);
  await app.settle();
  await app.shot('$name-dark-zh');
  await app.useTheme(ThemeMode.light, Brightness.light);
  await app.settings.setLanguage(AppLanguage.english);
  await app.settle();
}

void main() {
  scenario('deleted messages in a row fold into a line that unfolds', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Launch window', invite: [me]);
    await me.join(room);
    await friend.sendText(room, 'Counting down');
    final firstRun = [
      for (var i = 1; i <= 3; i++) await friend.sendText(room, 'Typo $i'),
    ];
    final between = await friend.sendText(room, 'Hold on');
    final secondRun = [
      for (var i = 4; i <= 5; i++) await friend.sendText(room, 'Typo $i'),
    ];
    await friend.sendText(room, 'Scrubbed for today');
    final alone = await friend.sendText(room, 'Typo 6');
    await friend.sendText(room, 'What was that?', replyingTo: firstRun[1]);
    await friend.sendText(room, 'See you tomorrow');
    for (final eventId in [...firstRun, ...secondRun, alone]) {
      await friend.redact(room, eventId);
    }

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'notificationsEnabled': false},
    );
    await app.tap(find.text('Launch window'));
    await app.waitFor(_runOf(3));
    await app.waitFor(_runOf(2));
    await app.settle();
    expect(_notes, findsOneWidget, reason: 'the one deleted on its own');
    await _shootLightAndDark(app, 'folded');

    await app.tap(_runOf(3));
    await app.waitUntil(
      'the run to unfold',
      () => _notes.evaluate().length == 4,
    );
    await app.settle();
    expect(_runOf(3), findsOneWidget);
    await _shootLightAndDark(app, 'unfolded');

    await app.tap(_runOf(3));
    await app.waitUntil('the run to fold', () => _notes.evaluate().length == 1);

    await friend.redact(room, between);
    await app.waitFor(_runOf(6));
    await app.settle();
    expect(_runOf(3), findsNothing);
    expect(_runOf(2), findsNothing);
    expect(_notes, findsOneWidget);
    await app.shot('joined');

    await app.tap(_inChat(find.text('Message deleted')));
    await app.waitUntil(
      'the run of the message replied to to unfold',
      () => _notes.evaluate().length == 7,
    );
  });
}
