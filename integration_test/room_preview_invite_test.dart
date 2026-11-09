import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/scenario.dart';

void main() {
  scenario('an invite is previewed and accepted from its preview', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final host = await scenario.homeserver.register('host');
    final club = await host.createRoom(
      'Book Club',
      aliasLocalPart: 'club',
      invite: [me],
    );
    await host.setState(club, 'm.room.topic', '', {'topic': 'Books, mostly'});

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Book Club'));

    final sheet = find.byType(BottomSheet);
    final inviter = find.byKey(const ValueKey('invite-preview-inviter'));
    await app.waitFor(
      find.descendant(
        of: inviter,
        matching: find.textContaining('invited you'),
      ),
    );
    await app.waitFor(
      find.descendant(of: sheet, matching: find.text('Books, mostly')),
    );
    await app.settle();
    await app.shot('invite-preview');
    await app.resize(const Size(412, 915));
    await app.waitFor(inviter);
    await app.settle();
    await app.shot('invite-preview-narrow');
    await app.resize(null);
    await app.waitFor(inviter);
    expect(await host.joinedMembers(club), isNot(contains(me.userId)));

    await app.tap(
      find.descendant(
        of: sheet,
        matching: find.widgetWithText(FilledButton, 'Accept invite'),
      ),
    );
    await app.waitUntil(
      'the invite preview to close',
      () => sheet.evaluate().isEmpty,
    );
    expect(await host.joinedMembers(club), contains(me.userId));
  });
}
