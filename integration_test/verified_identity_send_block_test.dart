import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';

import 'support/headless_device.dart';
import 'support/logging_proxy.dart';
import 'support/scenario.dart';

void main() {
  // A room key shared with the new identity of someone the user verified
  // could not be taken back, so what the server receives is the proof.
  scenario('a verified contact with a new identity holds a message back until '
      'the verification is withdrawn', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final device = await HeadlessDevice.logIn(
      scenario.homeserver.url,
      friend,
      acceptsOtherUsers: true,
    );
    addTearDown(device.close);
    final room = await friend.createRoom('Sealed room', invite: [me]);
    // Their avatar on it is the way to their profile.
    await friend.sendText(room, 'Hello before sealing');
    await friend.enableEncryption(room);
    await me.join(room);
    // Verifying a user happens in the direct chat with them.
    await me.setAccountData('m.direct', {
      friend.userId: [room],
    });

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Sealed room'));
    await app.waitUntil(
      'the app to learn that the room is encrypted',
      () async => (await Hub.roomDetails(room)).isEncrypted,
    );

    // The name on the friend's avatar may still be their user id, and the
    // account's own avatar has the same size.
    await app.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is Avatar &&
            widget.radius == 14 &&
            widget.name.contains(friend.localpart),
      ),
    );
    await app.tap(find.text('Verify').hitTestable());
    await app.tap(find.text('They Match').hitTestable());
    await app.waitFor(find.text('${friend.userId} is now verified.'));
    await app.tap(find.text('OK').hitTestable());

    await device.resetIdentity(friend.password);
    await app.tap(find.byTooltip('Back'));
    await app.waitFor(find.textContaining('identity has changed'));

    List<RecordedRequest> encryptedSends() => scenario.homeserver.requests
        .fromApp(method: 'PUT')
        .where((request) => request.path.contains('/send/m.room.encrypted/'))
        .toList();
    final sentBefore = encryptedSends().length;
    await app.enterText(
      find.widgetWithText(TextField, 'Write a message'),
      'Not for the new keys',
    );
    await app.tap(find.byTooltip('Send message'));
    final heldBack = find.text(
      "Not sent: ${friend.localpart}'s identity has changed",
    );
    // Failing is where the send stops for good, so nothing can still be on
    // its way here.
    await app.waitFor(heldBack);
    expect(encryptedSends(), hasLength(sentBefore));
    await app.shot('held-back');

    await app.tap(heldBack);
    await app.tap(find.text('Review ${friend.localpart}').hitTestable());
    await app.tap(find.text('Withdraw verification').hitTestable());
    await app.waitFor(find.textContaining('Withdraw your verification of'));
    await app.settle();
    await app.shot('withdraw-confirm');
    await app.tap(find.text('Withdraw').hitTestable());
    await app.waitUntil(
      'the verification to be withdrawn',
      () => find.text('Withdraw').evaluate().isEmpty,
    );
    await app.tap(find.byTooltip('Back'));

    await app.tap(heldBack);
    await app.tap(find.text('Retry').hitTestable());
    await app.waitUntil(
      'the message to reach the server',
      () => encryptedSends()
          .skip(sentBefore)
          .any((request) => request.status == 200),
    );
    await app.waitUntil('the caption to go', () => heldBack.evaluate().isEmpty);
  });
}
