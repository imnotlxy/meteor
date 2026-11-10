import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/headless_device.dart';
import 'support/scenario.dart';

void main() {
  // The avatar beside a message used to be the only way to a profile, which
  // someone who has not written yet does not have. Signing their identity is
  // what the server sees of a verification.
  scenario('someone who has not written in a direct chat is verified from its '
      'menu and listed in its details', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final device = await HeadlessDevice.logIn(
      scenario.homeserver.url,
      friend,
      acceptsOtherUsers: true,
    );
    addTearDown(device.close);
    final room = await friend.createRoom('Quiet chat', invite: [me]);
    await friend.enableEncryption(room);
    await me.join(room);
    await me.setAccountData('m.direct', {
      friend.userId: [room],
    });

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Quiet chat'));
    await app.waitUntil(
      'the app to learn that the room is an encrypted direct chat',
      () async {
        final details = await Hub.roomDetails(room);
        return details.isEncrypted && details.isDirect;
      },
    );

    await app.tap(find.byIcon(Icons.more_vert));
    await app.tap(find.text('View profile').hitTestable());
    await app.waitFor(find.text(friend.userId));
    expect(find.text('Message'), findsNothing);
    await app.settle();
    await app.shot('profile-from-menu');
    await app.tap(find.text('Verify').hitTestable());
    await app.tap(find.text('They Match').hitTestable());
    await app.waitFor(find.text('${friend.userId} is now verified.'));
    await app.tap(find.text('OK').hitTestable());
    await app.waitUntil(
      "the friend's identity to be signed",
      () => scenario.homeserver.requests
          .fromApp(method: 'POST', pathEnding: '/keys/signatures/upload')
          .any((request) => request.status == 200),
    );
    await app.tap(find.byTooltip('Back'));

    await app.tap(
      find.descendant(
        of: find.byKey(const ValueKey('room-header')),
        matching: find.text('Quiet chat'),
      ),
    );
    await app.waitFor(find.text('Chatting with'));
    await app.settle();
    await app.shot('room-details');
    await app.tap(find.text(friend.userId).hitTestable());
    await app.waitFor(find.text('Verified'));
    expect(find.text('Message'), findsNothing);
  });
}
