// Calls as another client makes them: Element Call's compatibility mode,
// which rings with an MSC4075 notification.
import 'package:dbus/dbus.dart';

import '../../test/support/fake_notification_server.dart';
import 'actor.dart';

const _callMember = 'org.matrix.msc3401.call.member';
const _notification = 'org.matrix.msc4075.rtc.notification';
const callDecline = 'org.matrix.msc4310.rtc.decline';

/// Puts [caller] into the room's call, the way Element Call's compatibility
/// mode does, and rings [callee] into it. Returns the notification's id.
Future<String> ring(Actor caller, Actor callee, String roomId) async {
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
Future<void> hangUp(Actor caller, String roomId) =>
    caller.setState(roomId, _callMember, _membershipKey(caller), {});

String _membershipKey(Actor actor) =>
    '_${actor.userId}_${actor.deviceId}_m.call';

/// Whether [event] declines the ring [ringId].
bool declinesRing(Map<String, Object?> event, String ringId) =>
    event['type'] == callDecline &&
    switch (event['content']) {
      {'m.relates_to': {'event_id': final String target}} => target == ringId,
      _ => false,
    };

/// The latest notification of a call that [server] was asked to show.
ReceivedNotification? lastCallNotification(FakeNotificationServer server) =>
    server.received
        .where(
          (notification) =>
              notification.hints['category'] ==
              const DBusString('call.incoming'),
        )
        .lastOrNull;
