import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/fake_notification_server.dart';
import 'support/actor.dart';
import 'support/scenario.dart';

const _callMember = 'org.matrix.msc3401.call.member';
const _notification = 'org.matrix.msc4075.rtc.notification';
const _decline = 'org.matrix.msc4310.rtc.decline';

/// Puts [caller] into the room's call, the way Element Call's compatibility
/// mode does, and rings [callee] into it. Returns the notification's id.
Future<String> _ring(Actor caller, Actor callee, String roomId) async {
  final membership = await caller.setState(
    roomId,
    _callMember,
    _membershipKey(caller),
    {
      'application': 'm.call',
      'call_id': '',
      'scope': 'm.room',
      'device_id': caller.deviceId,
      'membershipID': '${caller.userId}:${caller.deviceId}',
      'expires': const Duration(hours: 4).inMilliseconds,
      'm.call.intent': 'audio',
      'focus_active': {'type': 'livekit', 'focus_selection': 'multi_sfu'},
      'foci_preferred': [
        {'type': 'livekit', 'livekit_service_url': 'https://jwt.localhost'},
      ],
    },
  );
  return caller.sendEvent(roomId, _notification, {
    'slot_id': 'm.call#ROOM',
    'notification_type': 'ring',
    'm.mentions': {
      'user_ids': [callee.userId],
    },
    'm.relates_to': {'rel_type': 'm.reference', 'event_id': membership},
    'sender_ts': DateTime.now().millisecondsSinceEpoch,
    'lifetime': const Duration(seconds: 90).inMilliseconds,
    'm.call.intent': 'audio',
  });
}

/// Takes [caller] out of the call, which takes its ring back.
Future<void> _hangUp(Actor caller, String roomId) =>
    caller.setState(roomId, _callMember, _membershipKey(caller), {});

String _membershipKey(Actor actor) =>
    '_${actor.userId}_${actor.deviceId}_m.call';

void main() {
  scenario('a call ringing is notified of, declined from the notification, '
      'and the notification goes once the caller hangs up', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom(
      'Friend',
      invite: [me],
      isDirect: true,
    );
    await me.join(room);
    await friend.sendText(room, 'Calling you in a moment');

    final bus = DBusClient.session();
    addTearDown(bus.close);
    final server = await FakeNotificationServer.start(bus);

    final app = await scenario.launchApp(signedInAs: me);
    await app.waitFor(find.text('Friend'));

    ReceivedNotification? callNotification() => server.received
        .where(
          (notification) =>
              notification.hints['category'] ==
              const DBusString('call.incoming'),
        )
        .lastOrNull;

    final firstRing = await _ring(friend, me, room);
    await app.waitUntil(
      'the notification of the call',
      () => callNotification() != null,
    );
    await app.waitFor(find.textContaining('Incoming voice call'));
    final first = callNotification()!;
    expect(first.summary, 'friend');
    // Nothing made the room a direct chat for the app's account.
    expect(first.body, 'Incoming voice call · Call in Friend');
    expect(first.actions, [
      'default',
      'Open',
      'call-decline',
      'Decline',
      'call-accept',
      'Answer',
    ]);

    await _hangUp(friend, room);
    await app.waitUntil(
      'the notification taken back once the caller hung up',
      () => server.closedIds.contains(first.id),
    );
    await app.waitUntil(
      'the incoming call gone from the app',
      () => !find.textContaining('Incoming voice call').tryEvaluate(),
    );

    final secondRing = await _ring(friend, me, room);
    expect(secondRing, isNot(firstRing));
    await app.waitUntil(
      'the notification of the second call',
      () => callNotification()?.id != first.id,
    );
    final second = callNotification()!;
    await server.invoke(second.id, 'call-decline');
    await app.waitUntil(
      'the notification taken back once declined',
      () => server.closedIds.contains(second.id),
    );
    final decline = await friend.waitForEvent(
      room,
      (event) =>
          event['type'] == _decline &&
          switch (event['content']) {
            {'m.relates_to': {'event_id': final String target}} =>
              target == secondRing,
            _ => false,
          },
    );
    expect(decline['sender'], me.userId);
    await app.waitUntil(
      'the declined call gone from the app',
      () => !find.textContaining('Incoming voice call').tryEvaluate(),
    );
  });
}
